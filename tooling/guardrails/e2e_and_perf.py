"""Real-browser Playwright E2E tests, SSR latency/burst benchmarks, Web Vitals,
and embedded BrowserServer / DirectorServer live protocol & 50k-word speed checks.
"""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

from .static_guardrails import BUDGETS_PATH, REPO_ROOT, extract_embedded_html, load_budgets

WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_WS_FRAME_BYTES = 4 * 1024 * 1024

WEB_HTML_ROUTES: tuple[str, ...] = (
    "/",
    "/ios",
    "/docs",
    "/changelog",
    "/privacy",
    "/support",
    "/privacy.html",
    "/support.html",
)
WEB_AUX_ROUTES: tuple[str, ...] = ("/sitemap.xml", "/robots.txt", "/llms.txt")
WEB_ALL_SSR_ROUTES: tuple[str, ...] = WEB_HTML_ROUTES + WEB_AUX_ROUTES


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, math.ceil((pct / 100.0) * len(ordered)) - 1))
    return round(ordered[idx], 2)


def _http_get(url: str, timeout: float = 10.0) -> tuple[int, dict[str, str], bytes, float]:
    req = Request(url, headers={"User-Agent": "dante-guardrails/1.0"})
    t0 = time.perf_counter()
    try:
        with urlopen(req, timeout=timeout) as resp:
            body = resp.read()
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, headers, body, elapsed_ms
    except HTTPError as err:
        body = err.read()
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        headers = {k.lower(): v for k, v in err.headers.items()}
        return err.code, headers, body, elapsed_ms
    except (URLError, TimeoutError, OSError) as err:
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return 0, {}, str(err).encode("utf-8", errors="replace"), elapsed_ms


def _http_get_no_redirect(base_url: str, path: str, timeout: float = 5.0) -> tuple[int, dict[str, str]]:
    parsed = urlparse(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        conn.request("GET", path, headers={"User-Agent": "dante-guardrails/1.0"})
        resp = conn.getresponse()
        resp.read()
        headers = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, headers
    finally:
        conn.close()


class WorkerdPreviewServer:
    """Manages an isolated localhost `vite preview` server for built `web/`."""

    def __init__(self, repo_root: Path = REPO_ROOT, port: int | None = None) -> None:
        self.repo_root = repo_root
        self.web_dir = repo_root / "web"
        self.port = port or _find_free_port()
        self.base_url = f"http://127.0.0.1:{self.port}"
        self._proc: subprocess.Popen[bytes] | None = None
        self._log_file: Any = None

    def _read_log_tail(self) -> str:
        if self._log_file is None:
            return ""
        try:
            self._log_file.flush()
            self._log_file.seek(0)
            raw: bytes = self._log_file.read()
            return raw.decode("utf-8", errors="replace")[-4000:]
        except OSError:
            return ""

    def start(self, timeout_seconds: float = 30.0) -> None:
        vite_bin = self.web_dir / "node_modules" / ".bin" / "vite"
        if not vite_bin.is_file():
            raise RuntimeError(
                f"Vite binary missing at {vite_bin}. Run `npm --prefix web ci && npm --prefix web run build` first."
            )
        if not (self.web_dir / "dist" / "server").is_dir() or not (self.web_dir / "dist" / "client").is_dir():
            build = subprocess.run(
                ["npm", "--prefix", str(self.web_dir), "run", "build"],
                capture_output=True,
                text=True,
                check=False,
                timeout=180,
            )
            if build.returncode != 0:
                raise RuntimeError(f"web build failed:\n{build.stdout}\n{build.stderr}")

        # Redirect child stdout/stderr to a temporary file so the child can never deadlock on a full pipe.
        self._log_file = tempfile.TemporaryFile()
        self._proc = subprocess.Popen(
            [
                str(vite_bin),
                "preview",
                "--host",
                "127.0.0.1",
                "--port",
                str(self.port),
                "--strictPort",
            ],
            cwd=str(self.web_dir),
            stdout=self._log_file,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        deadline = time.monotonic() + timeout_seconds
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                out = self._read_log_tail()
                code = self._proc.returncode
                self.stop()
                raise RuntimeError(f"vite preview exited early (code {code}):\n{out}")
            status, _, _, _ = _http_get(f"{self.base_url}/", timeout=2.0)
            if status == 200:
                return
            time.sleep(0.25)
        out = self._read_log_tail()
        self.stop()
        raise RuntimeError(f"Timed out waiting for vite preview on {self.base_url}:\n{out}")

    def stop(self) -> None:
        if self._proc is not None:
            if self._proc.poll() is None:
                try:
                    os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
                except OSError:
                    self._proc.terminate()
                try:
                    self._proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(self._proc.pid), signal.SIGKILL)
                    except OSError:
                        self._proc.kill()
                    self._proc.wait(timeout=5)
            self._proc = None
        if self._log_file is not None:
            try:
                self._log_file.close()
            except OSError:
                pass
            self._log_file = None

    def __enter__(self) -> WorkerdPreviewServer:
        self.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stop()


# ---------------------------------------------------------------------------
# Embedded DirectorServer.swift live HTTP + WebSocket E2E harness
# ---------------------------------------------------------------------------


def extract_director_server_html(
    ws_port: int,
    auth_token: str,
    repo_root: Path = REPO_ROOT,
) -> str:
    swift_path = repo_root / "Textream/Textream/DirectorServer.swift"
    html, _js, err = extract_embedded_html(
        swift_path.read_text(encoding="utf-8"),
        "DirectorServer",
        ws_port=ws_port,
        auth_token=auth_token,
    )
    if err or html is None:
        raise RuntimeError(err or "Failed to extract embedded HTML from DirectorServer.swift")
    return html


def _ws_encode_frame(opcode: int, data: bytes) -> bytes:
    length = len(data)
    first = 0x80 | (opcode & 0x0F)
    if length < 126:
        header = struct.pack("!BB", first, length)
    elif length < 65536:
        header = struct.pack("!BBH", first, 126, length)
    else:
        header = struct.pack("!BBQ", first, 127, length)
    return header + data


def _ws_encode_text(payload: str) -> bytes:
    return _ws_encode_frame(0x1, payload.encode("utf-8"))


def _ws_read_frame(conn: socket.socket) -> tuple[bool, int, bytes] | None:
    """Read a single RFC-6455 frame. Timeout is only allowed before the first byte of a frame."""
    conn.settimeout(0.5)
    first_byte = conn.recv(1)
    if not first_byte:
        return None

    # Once a frame starts, use a generous read timeout so we never corrupt framing mid-packet.
    conn.settimeout(5.0)

    def _recv_exact(n: int) -> bytes | None:
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    second = _recv_exact(1)
    if second is None:
        return None
    fin = (first_byte[0] & 0x80) != 0
    opcode = first_byte[0] & 0x0F
    masked = (second[0] & 0x80) != 0
    length = second[0] & 0x7F
    if length == 126:
        ext = _recv_exact(2)
        if ext is None:
            return None
        length = struct.unpack("!H", ext)[0]
    elif length == 127:
        ext = _recv_exact(8)
        if ext is None:
            return None
        length = struct.unpack("!Q", ext)[0]
        if length & (1 << 63):
            return None
    if length > MAX_WS_FRAME_BYTES:
        return None
    mask_key = _recv_exact(4) if masked else b""
    if masked and mask_key is None:
        return None
    payload = _recv_exact(length)
    if payload is None:
        return None
    if masked and mask_key:
        payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
    return fin, opcode, payload


class DirectorServerLiveHarness:
    """Loopback HTTP + RFC-6455 WebSocket harness serving real DirectorServer.swift HTML."""

    def __init__(self, repo_root: Path = REPO_ROOT, auth_token: str = "dante-guardrail-token") -> None:
        self.repo_root = repo_root
        self.auth_token = auth_token
        self.http_port = 0
        self.ws_port = 0
        self.url = ""
        self.html = ""

        self._received_commands: list[dict[str, Any]] = []
        self.authenticated = threading.Event()
        self._lock = threading.Lock()
        self._clients: list[socket.socket] = []
        self._stop = threading.Event()
        self._http_server: ThreadingHTTPServer | None = None
        self._http_thread: threading.Thread | None = None
        self._ws_sock: socket.socket | None = None
        self._ws_thread: threading.Thread | None = None

    def snapshot_commands(self) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._received_commands)

    def start(self) -> None:
        # Bind WebSocket port 0 directly first so ws_port is guaranteed free and non-colliding.
        self._ws_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._ws_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._ws_sock.bind(("127.0.0.1", 0))
        self.ws_port = int(self._ws_sock.getsockname()[1])
        self._ws_sock.listen(8)
        self._ws_sock.settimeout(0.2)

        self.html = extract_director_server_html(self.ws_port, self.auth_token, repo_root=self.repo_root)
        html_bytes = self.html.encode("utf-8")

        class _Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Frame-Options", "DENY")
                self.end_headers()
                self.wfile.write(html_bytes)

            def log_message(self, _fmt: str, *_args: object) -> None:
                return

        self._http_server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self.http_port = int(self._http_server.server_address[1])
        self.url = f"http://127.0.0.1:{self.http_port}/"

        self._http_thread = threading.Thread(target=self._http_server.serve_forever, daemon=True)
        self._http_thread.start()
        self._ws_thread = threading.Thread(target=self._ws_accept_loop, daemon=True)
        self._ws_thread.start()

    def _ws_accept_loop(self) -> None:
        assert self._ws_sock is not None
        while not self._stop.is_set():
            try:
                conn, _ = self._ws_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            t = threading.Thread(target=self._handle_ws_client, args=(conn,), daemon=True)
            t.start()

    def _handle_ws_client(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(5.0)
            req = b""
            while b"\r\n\r\n" not in req and len(req) < 8192:
                chunk = conn.recv(2048)
                if not chunk:
                    return
                req += chunk
            if b"\r\n\r\n" not in req:
                return
            key_match = re.search(rb"Sec-WebSocket-Key:\s*(\S+)", req, re.IGNORECASE)
            if not key_match:
                return
            accept = base64.b64encode(
                hashlib.sha1(key_match.group(1) + WS_MAGIC.encode("ascii")).digest()  # noqa: S324  # RFC 6455 handshake
            ).decode("ascii")
            handshake = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode("ascii")
            conn.sendall(handshake)

            with self._lock:
                if self._stop.is_set():
                    return

            frag_opcode: int | None = None
            frag_buf = bytearray()
            conn_authenticated = False

            while not self._stop.is_set():
                try:
                    frame = _ws_read_frame(conn)
                except socket.timeout:
                    continue
                if frame is None:
                    break
                fin, opcode, payload = frame
                if opcode == 0x8:  # close
                    break
                if opcode == 0x9:  # ping -> pong
                    conn.sendall(_ws_encode_frame(0xA, payload))
                    continue
                if opcode == 0xA:  # pong
                    continue

                if opcode == 0x0:  # continuation
                    if frag_opcode is None or len(frag_buf) + len(payload) > MAX_WS_FRAME_BYTES:
                        break
                    frag_buf.extend(payload)
                    if not fin:
                        continue
                    opcode = frag_opcode
                    payload = bytes(frag_buf)
                    frag_opcode = None
                    frag_buf.clear()
                elif not fin:
                    frag_opcode = opcode
                    frag_buf = bytearray(payload)
                    continue

                if opcode == 0x1:  # text
                    try:
                        cmd = json.loads(payload.decode("utf-8"))
                    except (UnicodeDecodeError, json.JSONDecodeError):
                        continue
                    if not isinstance(cmd, dict):
                        if not conn_authenticated:
                            try:
                                conn.sendall(_ws_encode_frame(0x8, struct.pack("!H", 4401)))
                            except OSError:
                                pass
                            break
                        continue
                    if not conn_authenticated:
                        if cmd.get("type") == "auth" and cmd.get("text") == self.auth_token:
                            conn_authenticated = True
                            with self._lock:
                                if not self._stop.is_set():
                                    self._clients.append(conn)
                                self._received_commands.append(cmd)
                            self.authenticated.set()
                            initial_state = {
                                "messageType": "state",
                                "isActive": False,
                                "isDone": False,
                                "isListening": False,
                                "highlightedCharCount": 0,
                                "totalCharCount": 0,
                                "audioLevels": [],
                            }
                            try:
                                conn.sendall(_ws_encode_text(json.dumps(initial_state)))
                            except OSError:
                                pass
                        else:
                            try:
                                conn.sendall(_ws_encode_frame(0x8, struct.pack("!H", 4401)))
                            except OSError:
                                pass
                            break
                        continue
                    with self._lock:
                        self._received_commands.append(cmd)
        except OSError:
            pass
        finally:
            with self._lock:
                if conn in self._clients:
                    self._clients.remove(conn)
            try:
                conn.close()
            except OSError:
                pass

    def broadcast_state(self, state: dict[str, Any]) -> None:
        frame = _ws_encode_text(json.dumps(state))
        with self._lock:
            clients = list(self._clients)
        for c in clients:
            try:
                c.sendall(frame)
            except OSError:
                pass

    def stop(self) -> None:
        self._stop.set()
        if self._http_server:
            self._http_server.shutdown()
            self._http_server.server_close()
            self._http_server = None
        if self._ws_sock:
            try:
                self._ws_sock.close()
            except OSError:
                pass
            self._ws_sock = None
        with self._lock:
            for c in self._clients:
                try:
                    c.close()
                except OSError:
                    pass
            self._clients.clear()
        if self._http_thread:
            self._http_thread.join(timeout=3.0)
            self._http_thread = None
        if self._ws_thread:
            self._ws_thread.join(timeout=3.0)
            self._ws_thread = None

    def __enter__(self) -> DirectorServerLiveHarness:
        self.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stop()


# ---------------------------------------------------------------------------
# E2E & Speed verification runners
# ---------------------------------------------------------------------------


def run_web_ssr_and_speed_checks(
    base_url: str,
    budgets: dict[str, Any],
    with_perf: bool = True,
) -> dict[str, Any]:
    """Verify every SSR route, redirect, 404, /appcast.xml, canonical tag, p95 latency, and burst."""
    speed_cfg = budgets.get("web_speed_budgets", {})
    p95_limit = float(speed_cfg.get("ssr_route_p95_ms", 200.0))
    max_limit = float(speed_cfg.get("ssr_route_max_ms", 500.0))
    burst_n = int(speed_cfg.get("ssr_burst_concurrency", 20))
    burst_p95_limit = float(speed_cfg.get("ssr_burst_p95_ms", 750.0))

    errors: list[str] = []
    route_metrics: dict[str, dict[str, Any]] = {}

    sample_count = 20 if with_perf else 1
    for route in WEB_ALL_SSR_ROUTES:
        url = f"{base_url}{route}"
        status, _, body, _ = _http_get(url)
        if status != 200:
            errors.append(f"SSR route {route} returned HTTP {status} (expected 200).")
            continue

        text = body.decode("utf-8", errors="replace")
        if route in WEB_HTML_ROUTES:
            canonical_count = len(re.findall(r'rel="canonical"', text))
            if canonical_count != 1:
                errors.append(f"SSR route {route} has {canonical_count} canonical tags (expected 1).")
            if route == "/" and "Stay on script." not in text:
                errors.append("Home route `/` missing expected hero headline `Stay on script.`.")
        elif route == "/sitemap.xml":
            if "https://creators.usedante.app/" not in text or "/compare/" in text:
                errors.append("/sitemap.xml failed canonical origin or retired-path contract.")
        elif route == "/robots.txt":
            if "Sitemap:" not in text:
                errors.append("/robots.txt missing Sitemap directive.")
        elif route == "/llms.txt":
            if "creators.usedante.app" not in text:
                errors.append("/llms.txt missing creators.usedante.app reference.")

        samples: list[float] = []
        for _ in range(sample_count):
            st, _, _, ms = _http_get(url)
            if st != 200:
                errors.append(f"SSR route {route} flaked with HTTP {st} during timing run.")
            samples.append(ms)

        p50 = _percentile(samples, 50)
        p95 = _percentile(samples, 95)
        mx = round(max(samples), 2)
        route_metrics[route] = {"p50_ms": p50, "p95_ms": p95, "max_ms": mx, "samples": len(samples)}
        if with_perf:
            if p95 > p95_limit:
                errors.append(f"SSR speed budget exceeded on {route}: p95 {p95}ms > {p95_limit}ms.")
            if mx > max_limit:
                errors.append(f"SSR max latency exceeded on {route}: max {mx}ms > {max_limit}ms.")

    # /appcast.xml must serve either 200 (upstream reachable) or 503 (clean fallback offline).
    appcast_status, _, _, _ = _http_get(f"{base_url}/appcast.xml", timeout=10.0)
    if appcast_status not in {200, 503}:
        errors.append(f"/appcast.xml returned unexpected HTTP {appcast_status} (expected 200 or 503).")

    # 404 & retired /compare/* 301 redirect contracts.
    st_404, _, _, _ = _http_get(f"{base_url}/does-not-exist-guardrail-check")
    if st_404 != 404:
        errors.append(f"Missing route returned HTTP {st_404} (expected 404).")

    for retired in ("/compare/elgato", "/compare/promptsmart"):
        try:
            st_301, hdrs = _http_get_no_redirect(base_url, retired)
            loc = hdrs.get("location", "")
            if st_301 != 301 or loc != "/":
                errors.append(f"Retired route {retired} returned HTTP {st_301} Location={loc!r} (expected 301 /).")
        except OSError as exc:
            errors.append(f"Retired route {retired} request failed: {exc}")

    # Concurrent burst load test across `/` and `/changelog`.
    burst_targets = [f"{base_url}/" if i % 2 == 0 else f"{base_url}/changelog" for i in range(burst_n)]
    burst_latencies: list[float] = []
    burst_failures = 0
    with ThreadPoolExecutor(max_workers=burst_n) as pool:
        for st, _, _, ms in pool.map(lambda u: _http_get(u, timeout=10.0), burst_targets):
            burst_latencies.append(ms)
            if st != 200:
                burst_failures += 1

    burst_p95 = _percentile(burst_latencies, 95)
    if burst_failures > 0:
        errors.append(f"SSR concurrent burst ({burst_n} reqs) had {burst_failures} non-200 response(s).")
    if with_perf and burst_p95 > burst_p95_limit:
        errors.append(f"SSR concurrent burst p95 latency {burst_p95}ms > {burst_p95_limit}ms limit.")

    return {
        "name": "web_ssr_and_speed",
        "passed": len(errors) == 0,
        "errors": errors,
        "metrics": {
            "routes": route_metrics,
            "appcast_status": appcast_status,
            "burst": {
                "concurrency": burst_n,
                "failures": burst_failures,
                "p50_ms": _percentile(burst_latencies, 50),
                "p95_ms": burst_p95,
                "max_ms": round(max(burst_latencies), 2) if burst_latencies else 0.0,
            },
        },
    }


def run_web_browser_e2e_and_vitals(
    base_url: str,
    budgets: dict[str, Any],
    with_perf: bool = True,
) -> dict[str, Any]:
    """Run real headless Chromium E2E across all web routes, interactive journeys, and Web Vitals."""
    from playwright.sync_api import sync_playwright  # noqa: PLC0415

    speed_cfg = budgets.get("web_speed_budgets", {})
    dcl_limit = float(speed_cfg.get("browser_dom_content_loaded_ms", 2000.0))
    load_limit = float(speed_cfg.get("browser_load_ms", 3000.0))
    fcp_limit = float(speed_cfg.get("browser_fcp_ms", 1500.0))
    cls_limit = float(speed_cfg.get("browser_cls_max", 0.1))
    dom_limit = int(speed_cfg.get("browser_max_dom_nodes", 2500))

    errors: list[str] = []
    vitals_by_route: dict[str, dict[str, Any]] = {}
    journeys_passed: list[str] = []

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            # 1. Route audit on Desktop (1440x900) and Mobile (390x844).
            for viewport_name, vp in (("desktop", {"width": 1440, "height": 900}), ("mobile", {"width": 390, "height": 844})):
                routes_to_check = (
                    ("/", "/ios", "/docs", "/changelog", "/privacy", "/support")
                    if viewport_name == "desktop"
                    else ("/", "/docs", "/changelog")
                )
                for route in routes_to_check:
                    key = f"{viewport_name}:{route}"
                    context = browser.new_context(viewport=vp)
                    context.add_init_script(
                        """
                        window.__guardrailCLS = 0;
                        try {
                          new PerformanceObserver((list) => {
                            for (const entry of list.getEntries()) {
                              if (!entry.hadRecentInput) window.__guardrailCLS += entry.value;
                            }
                          }).observe({ type: 'layout-shift', buffered: true });
                        } catch (_) {}
                        """
                    )
                    page = context.new_page()
                    console_errors: list[str] = []
                    page_errors: list[str] = []
                    failed_requests: list[str] = []
                    page.on(
                        "console",
                        lambda msg, errs=console_errors: errs.append(msg.text) if msg.type == "error" else None,
                    )
                    page.on("pageerror", lambda exc, errs=page_errors: errs.append(str(exc)))
                    page.on(
                        "response",
                        lambda resp, errs=failed_requests: errs.append(f"{resp.status} {resp.url}")
                        if resp.url.startswith(base_url) and resp.status >= 400
                        else None,
                    )
                    try:
                        page.goto(f"{base_url}{route}", wait_until="load", timeout=15000)
                        page.wait_for_function(
                            "() => performance.getEntriesByName('first-contentful-paint').length > 0",
                            timeout=5000,
                        )
                        audit = page.evaluate(
                            """() => {
                              const nav = performance.getEntriesByType('navigation')[0];
                              const fcpEntry = performance.getEntriesByName('first-contentful-paint')[0];
                              const jsonLdErrors = [];
                              for (const s of document.querySelectorAll('script[type="application/ld+json"]')) {
                                try { JSON.parse(s.textContent || ''); }
                                catch (e) { jsonLdErrors.push(String(e)); }
                              }
                              return {
                                dclMs: nav ? Math.round(nav.domContentLoadedEventEnd) : 0,
                                loadMs: nav ? Math.round(nav.loadEventEnd) : 0,
                                fcpMs: fcpEntry ? Math.round(fcpEntry.startTime) : 0,
                                cls: Number((window.__guardrailCLS || 0).toFixed(4)),
                                domNodes: document.querySelectorAll('*').length,
                                h1Count: document.querySelectorAll('h1').length,
                                overflowPx: Math.round(document.documentElement.scrollWidth - document.documentElement.clientWidth),
                                jsonLdErrors,
                              };
                            }"""
                        )

                        # Scroll lazy images into view so every visible image is verified to load.
                        page.evaluate(
                            """() => {
                              for (const img of document.querySelectorAll('img[loading="lazy"]')) {
                                if (!img.closest('[hidden]') && getComputedStyle(img).display !== 'none') {
                                  img.scrollIntoView({ behavior: 'instant', block: 'center' });
                                }
                              }
                              window.scrollTo(0, 0);
                            }"""
                        )
                        page.wait_for_function(
                            """() => Array.from(document.querySelectorAll('img'))
                              .filter(img => !img.closest('[hidden]') && getComputedStyle(img).display !== 'none')
                              .every(img => img.complete)""",
                            timeout=8000,
                        )
                        audit["brokenImgs"] = page.evaluate(
                            """() => Array.from(document.querySelectorAll('img'))
                              .filter(img => !img.closest('[hidden]') && getComputedStyle(img).display !== 'none')
                              .filter(img => !img.complete || img.naturalWidth === 0)
                              .map(img => img.getAttribute('src'))"""
                        )
                        vitals_by_route[key] = audit

                        if console_errors:
                            errors.append(f"[{key}] console.error: {console_errors[:3]}")
                        if page_errors:
                            errors.append(f"[{key}] uncaught pageerror: {page_errors[:3]}")
                        if failed_requests:
                            errors.append(f"[{key}] failed same-origin requests: {failed_requests[:3]}")
                        if audit["brokenImgs"]:
                            errors.append(f"[{key}] broken visible images: {audit['brokenImgs']}")
                        if audit["jsonLdErrors"]:
                            errors.append(f"[{key}] invalid JSON-LD: {audit['jsonLdErrors']}")
                        if audit["h1Count"] != 1:
                            errors.append(f"[{key}] expected exactly 1 <h1>, found {audit['h1Count']}.")
                        if audit["overflowPx"] > 2:
                            errors.append(f"[{key}] horizontal overflow of {audit['overflowPx']}px detected.")

                        if with_perf and viewport_name == "desktop":
                            if audit["fcpMs"] <= 0:
                                errors.append(f"[{key}] FCP metric was not recorded (0ms).")
                            elif audit["fcpMs"] > fcp_limit:
                                errors.append(f"[{key}] FCP {audit['fcpMs']}ms > {fcp_limit}ms.")
                            if audit["dclMs"] > dcl_limit:
                                errors.append(f"[{key}] DOMContentLoaded {audit['dclMs']}ms > {dcl_limit}ms.")
                            if audit["loadMs"] > load_limit:
                                errors.append(f"[{key}] Load {audit['loadMs']}ms > {load_limit}ms.")
                            if audit["cls"] > cls_limit:
                                errors.append(f"[{key}] CLS {audit['cls']} > {cls_limit}.")
                            if audit["domNodes"] > dom_limit:
                                errors.append(f"[{key}] DOM nodes {audit['domNodes']} > {dom_limit}.")
                    except Exception as exc:
                        errors.append(f"[{key}] E2E route check failed: {exc}")
                    finally:
                        context.close()

            # 2. Interactive end-to-end user journeys on desktop with retrying Playwright waits.
            ctx = browser.new_context(viewport={"width": 1440, "height": 900})
            page = ctx.new_page()
            journey_errors: list[str] = []
            page.on("pageerror", lambda e: journey_errors.append(str(e)))
            page.on("console", lambda m: journey_errors.append(m.text) if m.type == "error" else None)

            try:
                page.goto(f"{base_url}/", wait_until="load", timeout=15000)

                # Journey A: MacStudioShowcase tabs + dark/light screenshot toggle
                try:
                    page.get_by_role("tab", name="Script Editor").click()
                    page.locator("#showcase-panel-editor").wait_for(state="visible", timeout=5000)
                    page.get_by_role("button", name=re.compile(r"Switch screenshot preview to Dark Mode", re.I)).click()
                    page.wait_for_function(
                        "() => (document.querySelector('#showcase-panel-editor img')?.getAttribute('src') || '').includes('dark')",
                        timeout=5000,
                    )
                    journeys_passed.append("hero_showcase_tabs_and_dark_preview")
                except Exception as exc:
                    errors.append(f"Journey A (hero showcase) failed: {exc}")

                # Journey B: Theme preference persistence across full SSR + hydration reload
                # Public SiteHeader removed ThemeToggle in PR #167 (now inside authenticated StudioSidebar),
                # so click the radio when present on `/` and otherwise exercise the pre-paint dante-theme
                # localStorage bootstrap script across full reloads for both dark and light themes.
                try:
                    dark_radio = page.get_by_role("radio", name="Dark").first
                    if dark_radio.count() > 0 and dark_radio.is_visible():
                        dark_radio.click()
                        page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'", timeout=5000)
                        page.reload(wait_until="load", timeout=15000)
                        page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'", timeout=5000)
                    else:
                        page.evaluate("() => window.localStorage.setItem('dante-theme', 'dark')")
                        page.reload(wait_until="load", timeout=15000)
                        page.wait_for_function("() => document.documentElement.dataset.theme === 'dark'", timeout=5000)
                        page.evaluate("() => window.localStorage.setItem('dante-theme', 'light')")
                        page.reload(wait_until="load", timeout=15000)
                        page.wait_for_function("() => document.documentElement.dataset.theme === 'light'", timeout=5000)
                        page.evaluate("() => window.localStorage.removeItem('dante-theme')")
                        page.reload(wait_until="load", timeout=15000)
                    journeys_passed.append("theme_toggle_and_reload_persistence")
                except Exception as exc:
                    errors.append(f"Journey B (theme persistence) failed: {exc}")

                # Journey C: Creator Presets tabs + All Features drawer
                try:
                    page.get_by_role("tab", name="Shorts").click()
                    page.locator("#preset-panel-shorts").wait_for(state="visible", timeout=5000)
                    page.get_by_role("button", name=re.compile(r"See all \d+ studio features", re.I)).click()
                    page.locator("#all-features-list").wait_for(state="visible", timeout=5000)
                    journeys_passed.append("creator_presets_and_feature_drawer")
                except Exception as exc:
                    errors.append(f"Journey C (presets & feature drawer) failed: {exc}")

                # Journey D: Download Modal open, DMG link verification, Escape close
                try:
                    page.get_by_role("button", name=re.compile(r"Download for Mac", re.I)).first.click()
                    dialog_heading = page.get_by_role("heading", name="Download Dante for Mac")
                    dialog_heading.wait_for(state="visible", timeout=5000)
                    dmg_href = (
                        page.get_by_role("link", name=re.compile(r"Download v[\d.]+ for Mac", re.I)).get_attribute("href")
                        or ""
                    )
                    if not dmg_href.startswith("https://github.com/PlaybookMediaLLC/"):
                        raise AssertionError(f"Unexpected DMG link: {dmg_href!r}")
                    page.keyboard.press("Escape")
                    dialog_heading.wait_for(state="hidden", timeout=5000)
                    journeys_passed.append("download_modal_and_escape_close")
                except Exception as exc:
                    errors.append(f"Journey D (download modal) failed: {exc}")

                # Journey E: Cross-page client navigation to /docs and /changelog
                try:
                    page.locator("header").get_by_role("link", name=re.compile(r"Docs|Guide", re.I)).first.click()
                    page.wait_for_url(re.compile(r"/docs"), timeout=10000)
                    page.wait_for_function("() => document.querySelectorAll('h1').length === 1", timeout=5000)
                    page.locator('a[href="/changelog"]').first.click()
                    page.wait_for_url(re.compile(r"/changelog"), timeout=10000)
                    page.wait_for_function("() => document.querySelectorAll('h1').length === 1", timeout=5000)
                    journeys_passed.append("client_router_navigation")
                except Exception as exc:
                    errors.append(f"Journey E (client navigation) failed: {exc}")

                if journey_errors:
                    errors.append(f"Interactive journeys emitted browser errors: {journey_errors[:3]}")
            except Exception as exc:
                errors.append(f"Interactive journeys setup failed: {exc}")
            finally:
                ctx.close()
        finally:
            browser.close()

    return {
        "name": "web_browser_e2e_and_vitals",
        "passed": len(errors) == 0,
        "errors": errors,
        "metrics": {
            "journeys_passed": journeys_passed,
            "vitals": vitals_by_route,
        },
    }


def run_embedded_servers_e2e_and_speed(
    repo_root: Path = REPO_ROOT,
    budgets: dict[str, Any] | None = None,
    with_perf: bool = True,
) -> dict[str, Any]:
    """Run live Chromium E2E & speed benchmarks against real DirectorServer and BrowserServer HTML."""
    from playwright.sync_api import sync_playwright  # noqa: PLC0415

    budgets = budgets or load_budgets()
    emb_cfg = budgets.get("embedded_server_speed_budgets", {})
    director_p95_limit = float(emb_cfg.get("director_state_update_p95_ms", 100.0))
    browser_render_limit = float(emb_cfg.get("browser_50k_words_render_ms", 2500.0))
    browser_fit_limit = float(emb_cfg.get("browser_50k_smart_fit_compute_ms", 500.0))

    errors: list[str] = []
    metrics: dict[str, Any] = {}

    # 1. Live DirectorServer E2E (auth, setText, read boundary, live edit, XSS, state latency, done/reset).
    try:
        with DirectorServerLiveHarness(repo_root=repo_root) as director:
            with sync_playwright() as p:
                browser = p.chromium.launch(headless=True)
                try:
                    page = browser.new_page(viewport={"width": 1280, "height": 800})
                    console_errs: list[str] = []
                    page_errs: list[str] = []
                    page.on("console", lambda m: console_errs.append(m.text) if m.type == "error" else None)
                    page.on("pageerror", lambda e: page_errs.append(str(e)))

                    page.goto(director.url, wait_until="domcontentloaded", timeout=10000)
                    if not director.authenticated.wait(timeout=5.0):
                        errors.append("DirectorServer E2E: client did not complete WebSocket auth handshake.")
                    else:
                        page.wait_for_function(
                            "() => document.getElementById('status-text').textContent === 'Connected'",
                            timeout=5000,
                        )

                        xss_script = "Welcome creators <img src=x onerror=window.__xss=1> to Dante studio live test."
                        page.evaluate(
                            """(txt) => {
                              const el = document.getElementById('edit-text');
                              el.textContent = txt;
                              window.__xss = 0;
                            }""",
                            xss_script,
                        )
                        page.click("#go-btn")

                        deadline = time.monotonic() + 3.0
                        set_text_cmd = None
                        while time.monotonic() < deadline:
                            for cmd in director.snapshot_commands():
                                if cmd.get("type") == "setText":
                                    set_text_cmd = cmd
                                    break
                            if set_text_cmd:
                                break
                            time.sleep(0.05)

                        if not set_text_cmd or "Dante studio" not in str(set_text_cmd.get("text", "")):
                            errors.append("DirectorServer E2E: clicking Go did not send expected `setText` command.")

                        # Stream 20 state updates and measure DOM mutation latency using MutationObserver polling.
                        update_latencies: list[float] = []
                        total_len = len(xss_script)
                        for step in range(1, 21):
                            chars = min(total_len, int(total_len * step / 25))
                            t0 = time.perf_counter()
                            director.broadcast_state(
                                {
                                    "isActive": True,
                                    "isDone": False,
                                    "isListening": True,
                                    "highlightedCharCount": chars,
                                    "totalCharCount": total_len,
                                    "audioLevels": [0.25] * 20,
                                }
                            )
                            page.wait_for_function(
                                f"() => document.getElementById('read-text').textContent.length >= {chars}",
                                polling=5,
                                timeout=3000,
                            )
                            update_latencies.append((time.perf_counter() - t0) * 1000.0)

                        director_p95 = _percentile(update_latencies, 95)
                        metrics["director_state_update_p95_ms"] = director_p95
                        if with_perf and director_p95 > director_p95_limit:
                            errors.append(
                                f"DirectorServer state update p95 latency {director_p95}ms > {director_p95_limit}ms."
                            )

                        xss_flag = page.evaluate("() => window.__xss")
                        if xss_flag != 0:
                            errors.append("DirectorServer E2E: XSS payload executed in browser!")
                        page.locator("#read-divider.visible").wait_for(state="visible", timeout=3000)

                        page.evaluate(
                            """() => {
                              const el = document.getElementById('edit-text');
                              el.textContent = el.textContent + ' Extra closing line.';
                              el.dispatchEvent(new Event('input', { bubbles: true }));
                            }"""
                        )
                        deadline = time.monotonic() + 3.0
                        saw_update = False
                        while time.monotonic() < deadline:
                            if any(c.get("type") == "updateText" for c in director.snapshot_commands()):
                                saw_update = True
                                break
                            time.sleep(0.05)
                        if not saw_update:
                            errors.append("DirectorServer E2E: live editing did not emit debounced `updateText`.")

                        director.broadcast_state(
                            {
                                "isActive": True,
                                "isDone": True,
                                "isListening": False,
                                "highlightedCharCount": total_len,
                                "totalCharCount": total_len,
                                "audioLevels": [0.0] * 20,
                            }
                        )
                        page.wait_for_selector("#done-overlay.show", timeout=3000)
                        page.click(".reset-btn")
                        page.wait_for_function(
                            "() => !document.getElementById('done-overlay').classList.contains('show')",
                            timeout=3000,
                        )

                    if console_errs:
                        errors.append(f"DirectorServer E2E console errors: {console_errs[:3]}")
                    if page_errs:
                        errors.append(f"DirectorServer E2E page errors: {page_errs[:3]}")
                finally:
                    browser.close()
    except Exception as exc:
        errors.append(f"DirectorServer E2E harness failed: {exc}")

    # 2. Live BrowserServer 50,000-word render & Smart Text Fit compute speed benchmark.
    try:
        scenarios_dir = repo_root / "tooling" / "pr-video-evidence" / "scenarios"
        if str(scenarios_dir) not in sys.path:
            sys.path.insert(0, str(scenarios_dir))
        from smart_text_fit_harness import SmartTextFitLiveHarness  # noqa: PLC0415

        huge_paragraph = " ".join(["creator", "studio", "teleprompter", "reads", "smoothly"] * 1000)
        fifty_k_paragraphs = [huge_paragraph] * 10  # 50,000 words

        browser_srv = SmartTextFitLiveHarness(auto_advance=False)
        browser_srv.start()
        try:
            with sync_playwright() as p:
                browser = p.chromium.launch(headless=True)
                try:
                    page = browser.new_page(viewport={"width": 1440, "height": 900})
                    b_console_errs: list[str] = []
                    b_page_errs: list[str] = []
                    page.on("console", lambda m: b_console_errs.append(m.text) if m.type == "error" else None)
                    page.on("pageerror", lambda e: b_page_errs.append(str(e)))

                    page.goto(browser_srv.url, wait_until="domcontentloaded", timeout=15000)
                    page.wait_for_function(
                        "() => window.__danteSmartFit && window.__danteSmartFit.getWords().length > 0",
                        timeout=10000,
                    )

                    t0 = time.perf_counter()
                    browser_srv.set_script(fifty_k_paragraphs)
                    page.wait_for_function(
                        "() => window.__danteSmartFit.getWords().length >= 50000",
                        timeout=15000,
                    )
                    render_ms = round((time.perf_counter() - t0) * 1000.0, 2)
                    metrics["browser_50k_words_render_ms"] = render_ms

                    fit_info = page.evaluate(
                        """() => {
                          const t0 = performance.now();
                          document.getElementById('smart-fit-btn').click();
                          const elapsedMs = Number((performance.now() - t0).toFixed(2));
                          const res = window.__danteSmartFit.getResult();
                          return { elapsedMs, fontSize: res ? res.fontSize : 0, atFloor: Boolean(res && res.atFloor) };
                        }"""
                    )
                    fit_ms = float(fit_info["elapsedMs"])
                    metrics["browser_50k_smart_fit_compute_ms"] = fit_ms
                    metrics["browser_50k_smart_fit_font_size"] = fit_info["fontSize"]

                    if fit_info["fontSize"] <= 0:
                        errors.append("BrowserServer 50k-word Smart Text Fit click did not produce a valid layout result.")
                    if with_perf and render_ms > browser_render_limit:
                        errors.append(
                            f"BrowserServer 50k-word render {render_ms}ms > {browser_render_limit}ms budget."
                        )
                    if with_perf and fit_ms > browser_fit_limit:
                        errors.append(
                            f"BrowserServer 50k-word Smart Text Fit compute {fit_ms}ms > {browser_fit_limit}ms budget."
                        )
                    if b_console_errs:
                        errors.append(f"BrowserServer 50k-word console errors: {b_console_errs[:3]}")
                    if b_page_errs:
                        errors.append(f"BrowserServer 50k-word page errors: {b_page_errs[:3]}")
                finally:
                    browser.close()
        finally:
            browser_srv.stop()
    except Exception as exc:
        errors.append(f"BrowserServer 50k-word E2E failed: {exc}")

    return {
        "name": "embedded_servers_e2e_and_speed",
        "passed": len(errors) == 0,
        "errors": errors,
        "metrics": metrics,
    }


def run_e2e_suite(
    repo_root: Path = REPO_ROOT,
    budgets_path: Path = BUDGETS_PATH,
    with_perf: bool = True,
) -> dict[str, Any]:
    """Execute full web E2E + SSR speed + Web Vitals + embedded server E2E & speed benchmarks."""
    budgets = load_budgets(budgets_path)
    checks: list[dict[str, Any]] = []

    try:
        with WorkerdPreviewServer(repo_root=repo_root) as preview:
            checks.append(run_web_ssr_and_speed_checks(preview.base_url, budgets, with_perf=with_perf))
            checks.append(run_web_browser_e2e_and_vitals(preview.base_url, budgets, with_perf=with_perf))
    except Exception as exc:
        checks.append(
            {
                "name": "workerd_preview_server",
                "passed": False,
                "errors": [f"Failed to start or run web preview E2E: {exc}"],
                "metrics": {},
            }
        )

    checks.append(run_embedded_servers_e2e_and_speed(repo_root=repo_root, budgets=budgets, with_perf=with_perf))

    passed = all(c["passed"] for c in checks)
    return {
        "suite": "e2e_and_perf",
        "passed": passed,
        "checks": checks,
        "error_count": sum(len(c["errors"]) for c in checks),
    }
