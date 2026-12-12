#!/usr/bin/env python3
"""Loopback file upload endpoint for PortableZCodeAgent.

The browser cannot write files into the chroot directly. This tiny HTTP server
accepts a JSON body ``{"name": "...", "data": "<base64>"}`` from the page and
stores it under ``PA_UPLOAD_DIR`` (default ``<workdir>/.pa-inbox``). The page
then inserts the returned path into the TUI input.

Security:
- bind 127.0.0.1 only; remote access is via the same tailscaled inbound proxy
  used by ttyd;
- a 64-hex token in the query string, compared in constant time;
- Origin (when present) must use the main ttyd port;
- size limit and filename sanitizing; files are created with mode 0600.
"""

from __future__ import annotations

import base64
import binascii
import fcntl
import hmac
import json
import os
import re
import secrets
import signal
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse


def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default)


ROOT = Path(env("PA_ROOT", str(Path(__file__).resolve().parent.parent)))
VAR = Path(env("PA_VAR", str(ROOT / "var")))
TOKEN_FILE = Path(env("PA_TOKEN_FILE", str(VAR / ".control-token")))
UPLOAD_DIR = Path(env("PA_UPLOAD_DIR", str(Path.home() / ".pa-inbox")))
WORKDIR = Path(env("PA_WORKDIR", str(Path.home())))
PID_FILE = Path(env("PA_PID_FILE", str(VAR / ".upload-server.pid")))
LOCK_FILE = Path(str(PID_FILE) + ".lock")
PAGE_PORT = int(env("PA_PAGE_PORT", "8901"))
BIND = env("PA_BIND", "127.0.0.1")
PORT = int(env("PA_UPLOAD_PORT", "8903"))
MAX_BYTES = int(env("PA_UPLOAD_MAX", "26214400"))


def log(message: str) -> None:
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{stamp}] {message}", flush=True)


def read_token() -> str:
    try:
        lines = TOKEN_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    return lines[0].strip() if lines else ""


def sanitize_name(name: str) -> str:
    name = str(name or "upload").replace("\\", "/")
    name = os.path.basename(name)
    name = re.sub(r"[^A-Za-z0-9._-]+", "_", name)
    name = name.strip("._") or "upload"
    if len(name) > 120:
        stem, ext = os.path.splitext(name)
        ext = ext[:16]
        name = stem[: 120 - len(ext)] + ext
    return name


class Handler(BaseHTTPRequestHandler):
    server_version = "PortableZCodeAgent-upload"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        # Never log the query string: it carries the token.
        path = self.path.split("?", 1)[0]
        sys.stderr.write(
            f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] "
            f"{self.command} {path} {self.client_address[0]}\n"
        )

    def _cors(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")

    def send_json(self, code: int, payload: dict) -> None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self._cors()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(data)
        except OSError:
            pass

    def do_OPTIONS(self) -> None:  # noqa: N802
        self.send_response(204)
        self._cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self) -> None:  # noqa: N802
        if urlparse(self.path).path == "/health":
            self.send_json(200, {"ok": True, "max_bytes": MAX_BYTES})
        else:
            self.send_json(404, {"ok": False, "error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        if parsed.path != "/upload":
            self.send_json(404, {"ok": False, "error": "not found"})
            return

        supplied = parse_qs(parsed.query).get("token", [""])[0]
        expected = read_token()
        if not expected or not hmac.compare_digest(supplied, expected):
            self.send_json(403, {"ok": False, "error": "forbidden"})
            return

        origin = self.headers.get("Origin")
        if origin:
            try:
                if urlparse(origin).port != PAGE_PORT:
                    self.send_json(403, {"ok": False, "error": "bad origin"})
                    return
            except ValueError:
                self.send_json(403, {"ok": False, "error": "bad origin"})
                return

        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0:
            self.send_json(400, {"ok": False, "error": "empty body"})
            return
        # base64 overhead + a little JSON slack
        if length > int(MAX_BYTES * 1.45) + 4096:
            self.send_json(413, {"ok": False, "error": "too large"})
            return

        body = self.rfile.read(length)
        try:
            payload = json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.send_json(400, {"ok": False, "error": "invalid JSON"})
            return

        data = payload.get("data")
        if not isinstance(data, str) or not data:
            self.send_json(400, {"ok": False, "error": "missing data"})
            return
        try:
            raw = base64.b64decode(data, validate=True)
        except (binascii.Error, ValueError):
            self.send_json(400, {"ok": False, "error": "invalid base64"})
            return
        if not raw:
            self.send_json(400, {"ok": False, "error": "empty file"})
            return
        if len(raw) > MAX_BYTES:
            self.send_json(413, {"ok": False, "error": "too large"})
            return

        try:
            UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
            os.chmod(UPLOAD_DIR, 0o700)
        except OSError as exc:
            log(f"cannot create upload dir {UPLOAD_DIR}: {exc}")
            self.send_json(500, {"ok": False, "error": "storage unavailable"})
            return

        safe = sanitize_name(payload.get("name", "upload"))
        stamp = time.strftime("%Y%m%d-%H%M%S")
        target = UPLOAD_DIR / f"{stamp}-{secrets.token_hex(3)}-{safe}"
        try:
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as fh:
                fh.write(raw)
        except OSError as exc:
            log(f"cannot write {target}: {exc}")
            self.send_json(500, {"ok": False, "error": "write failed"})
            return

        try:
            rel = os.path.relpath(target, WORKDIR)
            if rel.startswith(".."):
                rel = str(target)
        except ValueError:
            rel = str(target)
        log(f"uploaded {len(raw)} bytes -> {target}")
        self.send_json(
            200,
            {"ok": True, "path": str(target), "rel": rel, "size": len(raw)},
        )


def remove_pid_file() -> None:
    try:
        if PID_FILE.read_text(encoding="utf-8").strip() == str(os.getpid()):
            PID_FILE.unlink()
    except OSError:
        pass


def shutdown(_signum, _frame) -> None:
    remove_pid_file()
    log("upload server stopped")
    raise SystemExit(0)


def main() -> int:
    TOKEN_FILE.parent.mkdir(parents=True, exist_ok=True)
    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    lock_fh = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("another upload server is already running; exit")
        return 0

    PID_FILE.write_text(f"{os.getpid()}\n", encoding="utf-8")
    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    server = ThreadingHTTPServer((BIND, PORT), Handler)
    server.daemon_threads = True
    log(
        f"upload server listening on {BIND}:{PORT} "
        f"dir={UPLOAD_DIR} max={MAX_BYTES} page_port={PAGE_PORT}"
    )
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
        remove_pid_file()
        try:
            lock_fh.close()
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
