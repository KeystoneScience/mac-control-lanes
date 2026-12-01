"""Local, read-only checks. Never opens Chrome, starts Peekaboo or reads tokens."""
import json
import os
import socket
import stat
import subprocess
import sys

import client_sync
import helper_client
from settings import (
    BIN,
    CHROME,
    CONFIG,
    CURRENT,
    DATA,
    DEPS,
    HELPER_APP,
    HELPER_LAUNCHD_LABEL,
    HELPER_LAUNCHD_PLIST,
    HELPER_SOCKET,
    HOME,
    LAUNCHD_PLIST,
    PEEK_VERSION,
    lanes,
    load,
    resolved_paths,
)


def _socket_accepts(path):
    if not path.is_socket():
        return False
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(1.0)
            sock.connect(str(path))
        return True
    except OSError:
        return False


def _extension_present(ext_root):
    """True/False when the extension folder can be read; None when macOS privacy blocks reading it."""
    try:
        entries = os.listdir(ext_root)
    except FileNotFoundError:
        return False
    except PermissionError:
        return None
    return any((ext_root / name / "manifest.json").is_file() for name in entries)


def is_helper_agent_loaded(runner=subprocess.run):
    if sys.platform != "darwin":
        return True
    try:
        res = runner(
            ["/bin/launchctl", "print", f"gui/{os.getuid()}/{HELPER_LAUNCHD_LABEL}"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
            check=False,
        )
        return getattr(res, "returncode", 1) == 0
    except Exception:
        return False


def check_helper(
    *,
    helper_app=None,
    helper_socket=None,
    helper_plist=None,
    status_fn=None,
    agent_loaded_fn=None,
):
    app = helper_app if helper_app is not None else HELPER_APP
    sock = helper_socket if helper_socket is not None else HELPER_SOCKET
    plist = helper_plist if helper_plist is not None else HELPER_LAUNCHD_PLIST
    if not (app.is_dir() and (app / "Contents/MacOS/LanesHelper").is_file()):
        print("WARN Lanes Helper not installed (run ./install.sh to build for Electron background control)")
        return
    loaded = (agent_loaded_fn or is_helper_agent_loaded)()
    if not loaded:
        print(f"WARN Lanes Helper LaunchAgent not loaded (run: launchctl bootstrap gui/{os.getuid()} {plist})")
    st = (status_fn or (lambda: helper_client.status(sock)))()
    if not (st and st.get("ok")):
        print(f"WARN Lanes Helper installed ({app}) but socket refused connections or is not active ({sock})")
        return
    trusted = st.get("trusted") in (True, 1)
    if trusted:
        print(f"OK   Lanes Helper running (Accessibility granted, {sock})")
    else:
        print(
            f"WARN Lanes Helper running (Accessibility not granted, trusted={st.get('trusted')!r} — "
            f"enable {app.name} in System Settings -> Privacy & Security -> Accessibility)"
        )


def main():
    failures = []

    def check(ok, description):
        print(("OK   " if ok else "FAIL ") + description)
        if not ok:
            failures.append(description)

    cfg = load() if CONFIG.is_file() else {}
    paths = resolved_paths(cfg)
    check(sys.platform == "darwin", "macOS host")
    check(
        os.access(paths["peekaboo_cli"], os.X_OK) and (paths["peekaboo_app"] / "Contents/Info.plist").exists(),
        f"Pinned Peekaboo {PEEK_VERSION} CLI and bridge app",
    )
    if _socket_accepts(HOME / "Library/Application Support/Peekaboo/bridge.sock"):
        print("OK   Peekaboo bridge app running")
    else:
        # The CLI falls back to Peekaboo's on-demand daemon, so this degrades rather than breaks.
        print(
            "WARN Peekaboo bridge app not running (stale or missing bridge.sock); Peekaboo falls back to its "
            f"on-demand daemon. Restore with: open -g -a \"{paths['peekaboo_app']}\""
        )
    for entry, version in (("patchright-core", "1.64.3"), ("@playwright/mcp", "0.0.85")):
        manifest = DEPS / "node_modules" / entry / "package.json"
        check(manifest.exists() and json.loads(manifest.read_text())["version"] == version, f"{entry} {version}")
    runtime = DATA / "runtime.json"
    check(runtime.is_file() and os.access(json.loads(runtime.read_text())["node"], os.X_OK), "Recorded Node executable")
    check(
        CURRENT.is_symlink() and (CURRENT / "src/serialized-mcp.py").is_file() and (CURRENT / "src/launch.py").is_file(),
        "Active release symlink (current)",
    )
    for exe in ("agent-desktop-mcp", "agent-chrome-mcp", "agent-remote-mcp", "pair-chrome"):
        check(os.access(BIN / exe, os.X_OK), exe)
    if os.access(BIN / "bootstrap-chrome", os.X_OK):
        print("OK   bootstrap-chrome")
    else:
        print("INFO bootstrap-chrome not installed (run ./install.sh to add)")
    check(CONFIG.is_file(), "User configuration")
    if CONFIG.is_file():
        for key, row in cfg.get("profiles", {}).items():
            check((CHROME / row["directory"]).is_dir(), f"{key} profile exists")
            extensions = CHROME / row["directory"] / "Extensions" / "mmlmfjhmonkocbjadbfplnigmagldckm"
            present = _extension_present(extensions)
            if present is None:
                # Background jobs (e.g. the launchd updater) can be denied Chrome's data by macOS privacy.
                print(f"INFO {key} Playwright Extension not checked (macOS blocks this process from Chrome data)")
            else:
                check(present, f"{key} Playwright Extension files present")
            path = paths["tokens_dir"] / row["directory"]
            if path.exists() or path.is_symlink():
                info = path.lstat()
                check(
                    stat.S_ISREG(info.st_mode)
                    and stat.S_IMODE(info.st_mode) == 0o600
                    and info.st_uid == os.getuid()
                    and info.st_size > 0,
                    f"{key} pairing-file ownership and mode",
                )
            else:
                print(f"INFO {key} uses manual approval until paired")
        changes = client_sync.plan(cfg, lanes(cfg))
        for path, old, new in changes:
            if path.name == "GEMINI.md" and old != new:
                print(f"INFO Instructions in {path} differ (run ./install.sh to refresh)")
            else:
                check(old == new, f"Registered servers in {path}")
        if not changes:
            print("INFO no clients detected")
        for key in cfg.get("remotes", {}):
            print(f"INFO SSH lane {key} configured (no connection attempted)")
    check_helper()
    if LAUNCHD_PLIST.is_file():
        print(f"OK   Auto-update launchd agent installed ({LAUNCHD_PLIST})")
    else:
        print("INFO Auto-update launchd agent not installed")
    return int(bool(failures))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, KeyError, ValueError, TypeError) as error:
        raise SystemExit(str(error))
