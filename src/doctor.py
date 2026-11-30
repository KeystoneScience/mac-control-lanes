"""Local, read-only checks. Never opens Chrome, starts Peekaboo or reads tokens."""
import json
import os
import stat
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
    HELPER_LAUNCHD_PLIST,
    HELPER_SOCKET,
    HOME,
    LAUNCHD_PLIST,
    PEEK_VERSION,
    lanes,
    load,
    resolved_paths,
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
    check(
        (HOME / "Library/Application Support/Peekaboo/bridge.sock").is_socket(),
        "Peekaboo bridge socket (open the installed app if missing)",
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
            check(any(extensions.glob("*/manifest.json")), f"{key} Playwright Extension files present")
            path = paths["tokens_dir"] / row["directory"]
            if path.exists() or path.is_symlink():
                info = path.lstat()
                check(
                    stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.getuid(),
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
    if HELPER_APP.is_dir() and (HELPER_APP / "Contents/MacOS/LanesHelper").is_file():
        st = helper_client.status(HELPER_SOCKET)
        if st and st.get("ok"):
            if st.get("trusted"):
                print(f"OK   Lanes Helper running (Accessibility granted, {HELPER_SOCKET})")
            else:
                print(
                    f"INFO Lanes Helper running (Accessibility not granted — if {HELPER_APP.name} was just "
                    "installed or updated with ad-hoc signing, re-enable it in System Settings -> Privacy & Security -> Accessibility)"
                )
        else:
            print(f"INFO Lanes Helper installed ({HELPER_APP}) but socket not active ({HELPER_LAUNCHD_PLIST})")
    else:
        print("INFO Lanes Helper not installed (run ./install.sh to build for Electron background control)")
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
