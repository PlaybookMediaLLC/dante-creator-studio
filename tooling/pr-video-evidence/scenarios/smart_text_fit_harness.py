#!/usr/bin/env python3
"""Isolated live HTTP + WebSocket harness for Dante's BrowserServer teleprompter.

Extracts the exact production HTML template from `Textream/Textream/BrowserServer.swift`
(substituting only the ephemeral WebSocket port `\\(wsPort)` and Swift multiline string
escapes) and streams live `BrowserState` payloads over a real RFC 6455 WebSocket server
so Playwright tests and narrated PR video verification run against the actual
teleprompter implementation without mocking UI surfaces.
"""

from __future__ import annotations

import base64
from dataclasses import dataclass, field
import hashlib
import http.server
import json
import math
from pathlib import Path
import re
import socket
import socketserver
import struct
import threading
import time
from typing import Any
from urllib.parse import parse_qs, urlparse


REPO_ROOT = Path(__file__).resolve().parents[3]
BROWSER_SERVER_SWIFT = REPO_ROOT / "Textream" / "Textream" / "BrowserServer.swift"

STUDIO_SCRIPT_PARAGRAPHS = [
    "Welcome back to Dante Studio. Look straight into the camera lens and take a calm breath before your opening line.",
    "Smart Text Fit keeps your entire script inside the camera viewing area so your eyes stay naturally locked on the lens without scanning side to side.",
    "It optimizes line spacing first, paragraph spacing second, text width and margins third, and only adjusts font size as a last resort while preserving readability.",
    "Switch between smartphone, tablet, monitor, or DSLR beamsplitter setups anytime without interrupting active teleprompter playback.",
]

SHORT_SCRIPT_PARAGRAPHS = [
    "Welcome back to Dante Studio.",
]


def extract_browser_server_html(
    ws_port: int,
    swift_path: Path = BROWSER_SERVER_SWIFT,
    auth_token: str = "",
) -> str:
    """Extract exact HTML from BrowserServer.generateHTML(wsPort:authToken:) in BrowserServer.swift."""
    source = swift_path.read_text(encoding="utf-8")
    match = re.search(
        r'static func generateHTML\(wsPort: UInt16(?:,\s*authToken: String = "")?\) -> String \{\s*"""\n(.*?)\n\s*"""\s*\}',
        source,
        re.DOTALL,
    )
    if not match:
        raise RuntimeError(f"Could not locate BrowserServer.generateHTML in {swift_path}")

    raw_body = match.group(1)
    # Strip Swift multiline string indentation (8 spaces matching closing """).
    lines = raw_body.splitlines()
    non_empty = [line for line in lines if line.strip()]
    indent = min((len(line) - len(line.lstrip(" ")) for line in non_empty), default=0)
    dedented = "\n".join(line[indent:] if len(line) >= indent else line for line in lines)

    # Single-pass unescape of Swift double-backslash literals and interpolation substitution
    # so backslashes inside `auth_token` are never altered.
    def _replace_swift_token(m: re.Match[str]) -> str:
        tok = m.group(0)
        if tok == r"\\":
            return "\\"
        if tok == r"\(wsPort)":
            return str(ws_port)
        return auth_token

    html = re.sub(r"\\\\|\\\(wsPort\)|\\\(authToken\)", _replace_swift_token, dedented)
    return html


def tokenize_paragraphs(paragraphs: list[str]) -> tuple[list[str], list[int], int]:
    """Split paragraphs into BrowserState words, paragraphBreak indices, and totalCharCount."""
    words: list[str] = []
    breaks: list[int] = []
    for idx, paragraph in enumerate(paragraphs):
        p_words = paragraph.split()
        if not p_words:
            continue
        if idx > 0 and words:
            breaks.append(len(words))
        words.extend(p_words)
    total_chars = len(" ".join(words))
    return words, breaks, total_chars


def _ws_frame_text(payload: str) -> bytes:
    data = payload.encode("utf-8")
    length = len(data)
    if length < 126:
        header = struct.pack("!BB", 0x81, length)
    elif length < 65536:
        header = struct.pack("!BBH", 0x81, 126, length)
    else:
        header = struct.pack("!BBQ", 0x81, 127, length)
    return header + data


@dataclass
class LivePrompterState:
    paragraphs: list[str] = field(default_factory=lambda: list(STUDIO_SCRIPT_PARAGRAPHS))
    highlighted_char_count: int = 0
    is_listening: bool = True
    auto_advance: bool = True
    chars_per_tick: int = 4
    tick_counter: int = 0
    lock: threading.Lock = field(default_factory=threading.Lock)

    def snapshot(self, include_words: bool) -> dict[str, Any]:
        with self.lock:
            words, breaks, total_chars = tokenize_paragraphs(self.paragraphs)
            phase = self.tick_counter * 0.35
            levels = [
                round(0.18 + 0.65 * abs(math.sin(phase + i * 0.42)), 3)
                for i in range(30)
            ]
            joined = " ".join(words)
            spoken = joined[: self.highlighted_char_count]
            payload: dict[str, Any] = {
                "highlightedCharCount": min(self.highlighted_char_count, total_chars),
                "totalCharCount": total_chars,
                "audioLevels": levels,
                "isListening": self.is_listening,
                "isDone": False,
                "fontColor": "#ffffff",
                "cueColor": "rgb(255,214,10)",
                "hasNextPage": False,
                "isActive": True,
                "highlightWords": True,
                "lastSpokenText": spoken[-60:],
            }
            if include_words:
                payload["words"] = words
                payload["paragraphBreaks"] = breaks
            return payload

    def advance(self) -> None:
        with self.lock:
            self.tick_counter += 1
            if not self.auto_advance or not self.is_listening:
                return
            _, _, total_chars = tokenize_paragraphs(self.paragraphs)
            if total_chars <= 0:
                return
            self.highlighted_char_count = (self.highlighted_char_count + self.chars_per_tick) % max(1, total_chars - 12)

    def set_script(self, paragraphs: list[str], reset_progress: bool = True) -> None:
        with self.lock:
            self.paragraphs = list(paragraphs)
            if reset_progress:
                self.highlighted_char_count = 0


class _SimpleWebSocketServer:
    """Minimal RFC 6455 WebSocket broadcaster bound strictly to 127.0.0.1."""

    MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def __init__(self, state: LivePrompterState) -> None:
        self.state = state
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind(("127.0.0.1", 0))
        self.port: int = self._sock.getsockname()[1]
        self._sock.listen(16)
        self._sock.settimeout(0.2)
        self._stop_event = threading.Event()
        self._clients: dict[socket.socket, bool] = {}
        self._clients_lock = threading.Lock()
        self._accept_thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._tick_thread = threading.Thread(target=self._broadcast_loop, daemon=True)

    def start(self) -> None:
        self._accept_thread.start()
        self._tick_thread.start()

    def force_resend_words(self) -> None:
        with self._clients_lock:
            for client in list(self._clients.keys()):
                self._clients[client] = True

    MAX_CLIENTS = 32

    def stop(self) -> None:
        self._stop_event.set()
        try:
            self._sock.close()
        except OSError:
            pass
        with self._clients_lock:
            for client in list(self._clients.keys()):
                try:
                    client.close()
                except OSError:
                    pass
            self._clients.clear()
        if self._accept_thread.is_alive():
            self._accept_thread.join(timeout=2.0)
        if self._tick_thread.is_alive():
            self._tick_thread.join(timeout=2.0)

    def _accept_loop(self) -> None:
        while not self._stop_event.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handshake, args=(conn,), daemon=True).start()

    def _handshake(self, conn: socket.socket) -> None:
        registered = False
        try:
            conn.settimeout(2.0)
            req = conn.recv(4096).decode("utf-8", errors="ignore")
            key_match = re.search(r"Sec-WebSocket-Key:\s*([^\r\n]+)", req, re.IGNORECASE)
            if not key_match:
                conn.close()
                return
            ws_key = key_match.group(1).strip()
            accept = base64.b64encode(
                hashlib.sha1((ws_key + self.MAGIC).encode("utf-8"), usedforsecurity=False).digest()
            ).decode("ascii")
            response = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            )
            conn.sendall(response.encode("ascii"))
            conn.settimeout(0.5)
            initial = _ws_frame_text(json.dumps(self.state.snapshot(include_words=True)))
            conn.sendall(initial)
            with self._clients_lock:
                if self._stop_event.is_set() or len(self._clients) >= self.MAX_CLIENTS:
                    conn.close()
                    return
                self._clients[conn] = False
                registered = True
        except OSError:
            pass
        finally:
            if not registered:
                try:
                    conn.close()
                except OSError:
                    pass

    def _broadcast_loop(self) -> None:
        while not self._stop_event.is_set():
            time.sleep(0.12)
            if self._stop_event.is_set():
                break
            self.state.advance()
            with self._clients_lock:
                clients = list(self._clients.items())
            if not clients:
                continue
            dead: list[socket.socket] = []
            for conn, needs_words in clients:
                try:
                    payload = self.state.snapshot(include_words=needs_words)
                    conn.sendall(_ws_frame_text(json.dumps(payload)))
                    if needs_words:
                        with self._clients_lock:
                            if conn in self._clients:
                                self._clients[conn] = False
                except OSError:
                    dead.append(conn)
            if dead:
                with self._clients_lock:
                    for conn in dead:
                        self._clients.pop(conn, None)
                        try:
                            conn.close()
                        except OSError:
                            pass


class _ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class SmartTextFitLiveHarness:
    """Runs Dante's BrowserServer HTML + live WebSocket state on isolated localhost ports."""

    def __init__(self, auto_advance: bool = True) -> None:
        # Validate HTML template extraction before binding any listening socket.
        _ = extract_browser_server_html(0)
        self.state = LivePrompterState(auto_advance=auto_advance)
        self.ws_server = _SimpleWebSocketServer(self.state)
        try:
            self.html = extract_browser_server_html(self.ws_server.port)
        except Exception:
            self.ws_server.stop()
            raise
        self._http_server: _ThreadingHTTPServer | None = None
        self._http_thread: threading.Thread | None = None
        self.http_port: int = 0

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.http_port}/"

    def start(self) -> str:
        self.ws_server.start()
        harness = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:  # noqa: N802
                parsed = urlparse(self.path)
                if parsed.path == "/health":
                    body = b'{"ok":true}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return

                if parsed.path == "/api/script":
                    qs = parse_qs(parsed.query)
                    mode = (qs.get("mode") or ["studio"])[0]
                    if mode == "short":
                        harness.state.set_script(SHORT_SCRIPT_PARAGRAPHS)
                    else:
                        harness.state.set_script(STUDIO_SCRIPT_PARAGRAPHS)
                    harness.ws_server.force_resend_words()
                    body = json.dumps({"mode": mode}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return

                body = harness.html.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                self.wfile.write(body)

        self._http_server = _ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.http_port = self._http_server.server_address[1]
        self._http_thread = threading.Thread(target=self._http_server.serve_forever, daemon=True)
        self._http_thread.start()
        return self.url

    def set_script(self, paragraphs: list[str]) -> None:
        self.state.set_script(paragraphs)
        self.ws_server.force_resend_words()

    def stop(self) -> None:
        if self._http_server is not None:
            self._http_server.shutdown()
            self._http_server.server_close()
            self._http_server = None
        if self._http_thread is not None and self._http_thread.is_alive():
            self._http_thread.join(timeout=2.0)
            self._http_thread = None
        self.ws_server.stop()


def main() -> int:
    import argparse
    import os

    parser = argparse.ArgumentParser(description="Run isolated BrowserServer Smart Text Fit harness.")
    parser.add_argument("--port", type=int, default=0, help="Ignored; uses ephemeral port and prints URL.")
    args = parser.parse_args()
    _ = args

    harness = SmartTextFitLiveHarness(auto_advance=True)
    url = harness.start()
    url_file = os.environ.get("PR_EVIDENCE_URL_FILE", "").strip()
    if url_file:
        Path(url_file).write_text(url, encoding="utf-8")
    print(f"Smart Text Fit live teleprompter ready at {url}", flush=True)
    try:
        while True:
            time.sleep(1.0)
    except KeyboardInterrupt:
        harness.stop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
