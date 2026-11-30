"""Provision checked releases and merge user-scope MCP registrations."""
import argparse
import fcntl
import hashlib
import json
import os
import platform
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import client_sync
from settings import (
    APP,
    BIN,
    CONFIG,
    CURRENT,
    DATA,
    DEFAULT_REPO,
    DEPS,
    LAUNCHD_LABEL,
    LAUNCHD_PLIST,
    PEEK,
    PEEK_VERSION,
    RELEASES,
    atomic_write,
    lanes,
    load,
    resolved_paths,
)

ROOT = Path(__file__).resolve().parent.parent
EXAMPLE = ROOT / "config.example.toml"
ASSETS = {
    "peekaboo-macos-universal.tar.gz": "8144e52690aa133f5337a328fa558691bd4d2203f41bf57a11b5896f592a0737",
    f"Peekaboo-{PEEK_VERSION}.app.zip": "b64078157022720b31d20437a00f699a8082e8932cae65f1b75a2ae06f246f6c",
}
RELEASE_ITEMS = (
    "src",
    "deps",
    "tests",
    "config.example.toml",
    "install.sh",
    "doctor.sh",
    "update.sh",
    "python.sh",
)


def install_peekaboo(stage, paths):
    if paths["peekaboo_cli"].is_file() and (paths["peekaboo_app"] / "Contents/Info.plist").is_file():
        return
    if (PEEK / "peekaboo").is_file() and (APP / "Contents/Info.plist").is_file():
        return
    if PEEK.exists():
        raise ValueError(f"Incomplete Peekaboo directory: {PEEK}. Move it aside and rerun")
    for name, digest in ASSETS.items():
        dest = stage / name
        subprocess.run(
            [
                "curl", "--fail", "--location", "--silent", "--show-error", "--retry", "2",
                "--proto", "=https", "--output", str(dest),
                f"https://github.com/openclaw/Peekaboo/releases/download/v{PEEK_VERSION}/{name}",
            ],
            check=True,
        )
        with dest.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                raise ValueError(f"SHA-256 mismatch for {name}")
    cli = stage / "peekaboo-macos-universal"
    subprocess.run(["/usr/bin/tar", "-xzf", str(stage / "peekaboo-macos-universal.tar.gz"), "-C", str(stage)], check=True)
    subprocess.run(["/usr/bin/ditto", "-x", "-k", str(stage / f"Peekaboo-{PEEK_VERSION}.app.zip"), str(cli)], check=True)
    if not (cli / "peekaboo").is_file() or not (cli / "Peekaboo.app/Contents/Info.plist").is_file():
        raise ValueError("Unexpected Peekaboo release layout")
    cli.rename(PEEK)


def install_engines(stage):
    lock = ROOT / "deps/package-lock.json"
    patch = ROOT / "src/ensure-patchright-background.py"
    version = hashlib.sha256(lock.read_bytes() + patch.read_bytes()).hexdigest()[:16]
    dest = DATA / ("engines-" + version)
    if not dest.exists():
        work = stage / "engines"
        shutil.copytree(ROOT / "deps", work)
        subprocess.run(["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund"], cwd=work, check=True)
        bundle = work / "node_modules/patchright-core/lib/coreBundle.js"
        subprocess.run([sys.executable, "-I", str(patch), str(bundle)], check=True)
        work.rename(dest)
    if DEPS.is_symlink() and DEPS.resolve() == dest:
        return
    link = stage / "engine-link"
    link.symlink_to(dest)
    os.replace(link, DEPS)


def stage_release(stage):
    RELEASES.mkdir(mode=0o700, parents=True, exist_ok=True)
    release_id = f"rel-{time.strftime('%Y%m%d%H%M%S')}-{os.getpid()}"
    work = stage / release_id
    work.mkdir(mode=0o700)
    for item in RELEASE_ITEMS:
        src = ROOT / item
        if not src.exists():
            continue
        dst = work / item
        if src.is_dir():
            shutil.copytree(
                src,
                dst,
                ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".DS_Store"),
            )
        else:
            shutil.copy2(src, dst)
    sha_file = ROOT / ".release-sha"
    if sha_file.is_file():
        shutil.copy2(sha_file, work / ".release-sha")
    elif (ROOT / ".git").exists():
        res = subprocess.run(
            ["git", "-C", str(ROOT), "rev-parse", "HEAD"],
            capture_output=True, text=True, check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            (work / ".release-sha").write_text(res.stdout.strip() + "\n")
    dest = RELEASES / release_id
    work.rename(dest)
    link = stage / "current-link"
    link.symlink_to(dest)
    os.replace(link, CURRENT)
    # Keep current and the 1 previous release for rollback.
    existing = sorted(
        (p for p in RELEASES.iterdir() if p.is_dir()),
        key=lambda p: p.stat().st_mtime_ns,
        reverse=True,
    )
    for old in existing[2:]:
        if old.resolve() != dest.resolve():
            shutil.rmtree(old, ignore_errors=True)
    return dest


def write_runtime(node, repo):
    commands = {
        "agent-desktop-mcp": ("launch.py", "desktop"),
        "agent-chrome-mcp": ("launch.py", "chrome"),
        "agent-remote-mcp": ("launch.py", "remote"),
        "pair-chrome": ("save-chrome-token.py",),
    }
    for name, (script, *args) in commands.items():
        argv = [sys.executable, "-E", "-s", "-B", str(CURRENT / "src" / script), *args]
        wrapper = ("#!/bin/sh\nexec " + shlex.join(argv) + ' "$@"\n').encode()
        path = BIN / name
        if not path.exists() or path.read_bytes() != wrapper or not os.access(path, os.X_OK):
            atomic_write(path, wrapper, 0o700)
    path = DATA / "runtime.json"
    content = json.dumps({"node": node, "python": sys.executable, "repo": repo}, indent=2).encode()
    if not path.exists() or path.read_bytes() != content:
        atomic_write(path, content)


def install_launchd_agent():
    plist = {
        "Label": LAUNCHD_LABEL,
        "ProgramArguments": ["/bin/sh", str(CURRENT / "update.sh")],
        "RunAtLoad": True,
        "StartInterval": 21600,
        "EnvironmentVariables": {
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        },
        "StandardOutPath": str(DATA / "autoupdate.stdout.log"),
        "StandardErrorPath": str(DATA / "autoupdate.stderr.log"),
    }
    raw = plistlib.dumps(plist, fmt=plistlib.FMT_XML)
    LAUNCHD_PLIST.parent.mkdir(parents=True, exist_ok=True)
    changed = not LAUNCHD_PLIST.exists() or LAUNCHD_PLIST.read_bytes() != raw
    if changed:
        atomic_write(LAUNCHD_PLIST, raw, 0o644)
    uid = str(os.getuid())
    subprocess.run(["/bin/launchctl", "bootout", f"gui/{uid}/{LAUNCHD_LABEL}"],
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    subprocess.run(["/bin/launchctl", "bootstrap", f"gui/{uid}", str(LAUNCHD_PLIST)],
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def run(dry, auto_update=True):
    cfg = load(CONFIG if CONFIG.exists() else EXAMPLE)
    paths = resolved_paths(cfg)
    repo = cfg.get("repo", DEFAULT_REPO)
    servers = lanes(cfg)
    changes = client_sync.plan(cfg, servers)
    print(f"Peekaboo {PEEK_VERSION} (app and CLI) -> {paths['peekaboo_cli']} / {paths['peekaboo_app']}")
    print(f"Patchright 1.64.3 and Playwright MCP 0.0.85 -> {DEPS}")
    print(f"Release symlink -> {CURRENT}")
    print(f"Launchers -> {BIN}\nConfiguration -> {CONFIG}")
    print(f"Auto-update launchd agent -> {'enabled (every 6h + login)' if auto_update else 'disabled (--no-auto-update)'}")
    print("Servers:", ", ".join(servers))
    for path, old, new in changes:
        print(("Current " if old == new else "Merge   ") + str(path))
    if not changes:
        print("No client detected. Rerun after installing a client or set client_paths.")
    if dry:
        print("Dry run complete. No changes made.")
        return
    if sys.platform != "darwin" or int(platform.mac_ver()[0].split(".")[0]) < 15:
        raise ValueError("Peekaboo requires macOS 15 or newer")
    node = shutil.which("node")
    if not node or not shutil.which("npm") or int(
        subprocess.check_output([node, "-p", "process.versions.node.split('.')[0]"], text=True)
    ) < 20:
        raise ValueError("Install Node.js 20+ and npm on PATH, then rerun")
    with tempfile.TemporaryDirectory(dir=DATA) as temp:
        install_peekaboo(Path(temp), paths)
        install_engines(Path(temp))
        stage_release(Path(temp))
    write_runtime(node, repo)
    if not CONFIG.exists():
        atomic_write(CONFIG, EXAMPLE.read_bytes())
    client_sync.apply(changes)
    if auto_update:
        install_launchd_agent()
    print(f"Open {paths['peekaboo_app']}. Grant Peekaboo Accessibility and Screen Recording in System Settings, then reopen it.")
    print(f"Install the Playwright Extension in each configured profile and use {BIN}/pair-chrome LANE_ID.")
    print("Restart MCP clients to load their server lists. Run ./doctor.sh from the checkout.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--no-auto-update", action="store_true", help="Do not install the launchd auto-update agent")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.dry_run:
            run(True, auto_update=not args.no_auto_update)
        else:
            DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
            with (DATA / ".install.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                run(False, auto_update=not args.no_auto_update)
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
