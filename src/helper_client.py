"""Client for Lanes Helper.app Unix domain socket (~/.config/mac-control-lanes/helper.sock)."""
import json
import os
import socket
import subprocess
import time
from pathlib import Path

ELECTRON_CHROMIUM_MARKERS = (
    "Electron Framework.framework",
    "Codex Framework.framework",
    "Google Chrome Framework.framework",
    "Chromium Framework.framework",
)


def socket_path():
    override = os.environ.get("MCL_HELPER_SOCKET")
    if override:
        return Path(override).expanduser()
    conf = os.environ.get("MCL_CONFIG_DIR") or str(Path.home() / ".config/mac-control-lanes")
    return Path(conf).expanduser() / "helper.sock"


INPUT_OPS = ("click", "type", "key")


def _request(payload, timeout=3.0, sock_path=None):
    """Send one request; None when it was not delivered.

    Once input (click/type/key) has been sent, a lost or malformed reply means the input
    may already have happened, so it is reported as outcome_unknown rather than None.
    """
    path = Path(sock_path) if sock_path else socket_path()
    failure = None
    deadline = time.monotonic() + timeout
    try:
        if not path.is_socket():
            return None
        request = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(path))
            if payload.get("op") in INPUT_OPS:
                failure = {"ok": False, "error": "outcome_unknown", "lostReply": True}
            conn.sendall(request)
            chunks = []
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return failure
                conn.settimeout(remaining)
                data = conn.recv(4096)
                if not data:
                    return failure
                chunks.append(data)
                if b"\n" in data:
                    break
        reply = json.loads(b"".join(chunks).split(b"\n", 1)[0].decode("utf-8"))
        return reply if isinstance(reply, dict) and type(reply.get("ok")) is bool else failure
    except (OSError, ValueError):
        return failure


def status(sock_path=None):
    return _request({"op": "status"}, timeout=2.0, sock_path=sock_path)


def is_trusted(sock_path=None):
    res = status(sock_path=sock_path)
    return bool(res and res.get("ok") and res.get("trusted"))


def enable_ax(pid, sock_path=None):
    return _request({"op": "enable-ax", "pid": int(pid)}, timeout=2.0, sock_path=sock_path)


def click(pid, window_id, x, y, button="left", count=1, sock_path=None, *, no_activate=False):
    return _request(
        {
            "op": "click",
            "pid": int(pid),
            "windowId": int(window_id),
            "x": float(x),
            "y": float(y),
            "button": str(button),
            "count": int(count),
            **({"noActivate": True} if no_activate else {}),
        },
        timeout=5.0,
        sock_path=sock_path,
    )


def type_text(pid, text, window_id=None, method=None, sock_path=None, *, no_activate=False):
    req = {"op": "type", "pid": int(pid), "text": str(text)}
    if no_activate:
        req["noActivate"] = True
    if window_id is not None:
        req["windowId"] = int(window_id)
    if method is not None:
        req["method"] = str(method)
    return _request(req, timeout=max(10.0, len(text) * 0.02 + 5.0), sock_path=sock_path)


def press_key(pid, chord, window_id=None, sock_path=None, *, no_activate=False):
    req = {"op": "key", "pid": int(pid), "chord": str(chord)}
    if no_activate:
        req["noActivate"] = True
    if window_id is not None:
        req["windowId"] = int(window_id)
    return _request(req, timeout=5.0, sock_path=sock_path)


def process_start_time(pid):
    """Best-effort process start timestamp string for PID reuse detection, or None."""
    try:
        out = subprocess.check_output(
            ["/bin/ps", "-p", str(int(pid)), "-o", "lstart="],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=1.5,
        ).strip()
        return out or None
    except Exception:
        return None


def is_electron_or_chromium_pid(pid):
    """Best-effort check whether a PID belongs to an Electron or Chromium-based app."""
    try:
        out = subprocess.check_output(
            ["/bin/ps", "-p", str(int(pid)), "-o", "comm="],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=1.5,
        ).strip()
        if not out:
            return False
        exe = Path(out)
        # Walk up to *.app/Contents
        for parent in exe.parents:
            if parent.name == "Contents":
                frameworks = parent / "Frameworks"
                for marker in ELECTRON_CHROMIUM_MARKERS:
                    if (frameworks / marker).exists():
                        return True
                plist = parent / "Info.plist"
                if plist.is_file():
                    raw = plist.read_bytes()
                    if b"ElectronAsarIntegrity" in raw or b"AtomApplication" in raw:
                        return True
                break
    except Exception:
        pass
    return False
