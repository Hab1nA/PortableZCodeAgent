#!/usr/bin/env python3
"""Watch the ttyd access log for a specially-crafted takeover request.

The page cannot open a second WebSocket while ttyd runs with ``-m 1`` and the
other device still holds the only slot. It can, however, still perform an HTTP
request; ttyd logs the request path even for a 404. The page requests
``/__pa_takeover_<token>`` and this watcher validates the token from the log
before asking ``takeover.sh`` to restart the main ttyd. tmux (and the agent
inside it) stays alive.

This deliberately avoids a second listening port: the existing tailscaled
inbound proxy only needs to forward the ttyd port it already forwards.
"""

from __future__ import annotations

import fcntl
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

# Request path emitted by ttyd's access log, e.g.:
#   [2026/12/13 02:16:00:8155] N: HTTP /__pa_takeover_abc - 127.0.0.1
REQUEST_RE = re.compile(r"HTTP /__pa_takeover_([0-9a-fA-F]{16,})(?:\s|$)")
COOLDOWN_SECONDS = 3.0


def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default)


ROOT = Path(env("PA_ROOT", str(Path(__file__).resolve().parent.parent)))
VAR = Path(env("PA_VAR", str(ROOT / "var")))
TTYD_LOG = Path(env("PA_TTYD_LOG", str(VAR / "ttyd.log")))
TOKEN_FILE = Path(env("PA_TOKEN_FILE", str(VAR / ".control-token")))
TAKEOVER_LOG = Path(env("PA_TAKEOVER_LOG", str(VAR / "takeover.log")))
PID_FILE = Path(env("PA_PID_FILE", str(VAR / ".takeover-watch.pid")))
LOCK_FILE = Path(env("PA_WATCH_LOCK", str(PID_FILE) + ".lock"))
TAKEOVER_SCRIPT = Path(env("PA_TAKEOVER_SCRIPT", str(ROOT / "scripts/takeover.sh")))
SESSION = env("PA_SESSION", "zcode")


def log(message: str) -> None:
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{stamp}] {message}", flush=True)


def read_token() -> str:
    try:
        lines = TOKEN_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    return lines[0].strip() if lines else ""


def remove_pid_file() -> None:
    try:
        if PID_FILE.read_text(encoding="utf-8").strip() == str(os.getpid()):
            PID_FILE.unlink()
    except OSError:
        pass


def shutdown(_signum, _frame) -> None:
    remove_pid_file()
    log("watcher stopped")
    raise SystemExit(0)


class LogFollower:
    """Follow a growing/rotating log without losing the current position."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self._fh = None
        self._inode = -1

    def _open(self, seek_end: bool) -> None:
        self.close()
        try:
            fh = open(self.path, "r", encoding="utf-8", errors="replace")
        except FileNotFoundError:
            return
        if seek_end:
            fh.seek(0, os.SEEK_END)
        self._fh = fh
        try:
            self._inode = os.fstat(fh.fileno()).st_ino
        except OSError:
            self._inode = -1
        log(f"following {self.path}" + (" from end" if seek_end else " from start"))

    def close(self) -> None:
        if self._fh is not None:
            try:
                self._fh.close()
            except OSError:
                pass
        self._fh = None

    def readline(self) -> str:
        if self._fh is None:
            self._open(seek_end=True)
            if self._fh is None:
                return ""
        try:
            st = os.stat(self.path)
            if st.st_ino != self._inode:
                self._open(seek_end=False)
            else:
                pos = self._fh.tell()
                if st.st_size < pos:
                    # rotate_log() truncates in place; re-read from the start.
                    self._fh.seek(0)
        except FileNotFoundError:
            self._open(seek_end=True)
            return ""
        except OSError:
            pass
        try:
            return self._fh.readline()
        except (OSError, ValueError):
            self._open(seek_end=True)
            return ""


def main() -> int:
    if not TAKEOVER_SCRIPT.is_file():
        log(f"takeover script missing: {TAKEOVER_SCRIPT}")
        return 2

    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    lock_fh = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("another watcher is already running; exit")
        return 0

    PID_FILE.parent.mkdir(parents=True, exist_ok=True)
    PID_FILE.write_text(f"{os.getpid()}\n", encoding="utf-8")
    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    log(f"watcher started pid={os.getpid()} session={SESSION} log={TTYD_LOG}")

    follower = LogFollower(TTYD_LOG)
    last_action = 0.0
    try:
        while True:
            line = follower.readline()
            if not line:
                time.sleep(0.25)
                continue
            match = REQUEST_RE.search(line)
            if not match:
                continue
            supplied = match.group(1).lower()
            expected = read_token().lower()
            if not expected or supplied != expected:
                log("ignored takeover request with invalid token")
                continue
            now = time.monotonic()
            if now - last_action < COOLDOWN_SECONDS:
                log("ignored takeover request during cooldown")
                continue
            last_action = now
            log("valid takeover request; running takeover.sh")
            try:
                proc = subprocess.run(
                    [str(TAKEOVER_SCRIPT)],
                    env=os.environ.copy(),
                    capture_output=True,
                    text=True,
                    timeout=45,
                    check=False,
                )
            except (OSError, subprocess.TimeoutExpired) as exc:
                log(f"takeover.sh failed to run: {exc}")
                continue
            output = (proc.stdout + proc.stderr).strip()
            if output:
                for out_line in output.splitlines()[-10:]:
                    log(f"takeover.sh: {out_line}")
            log(f"takeover.sh exited {proc.returncode}")
    finally:
        follower.close()
        remove_pid_file()
        try:
            lock_fh.close()
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
