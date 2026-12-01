#!/usr/bin/env python3
"""Bounded retention for agent-owned browser and desktop capture output.

Usage:
  prune-agent-output.py chrome [LANE_NAME]
  prune-agent-output.py peekaboo

Safety guarantees:
- Only touches directories explicitly owned by this setup:
  1) ~/.local/share/mac-control-lanes/browser-output (24 h TTL + 200 MB total cap, oldest first)
  2) Empty playwright-artifacts-* directories older than 1 h in user temp dirs,
     owned by the current UID and not held open by any running process.
  3) peekaboo-observation-*.png files older than 24 h in user temp dirs,
     owned by the current UID.
- Never touches ~/Desktop, ~/Downloads, ~/Documents, ~/Pictures, or symlinks.
- Never fails a lane start (all filesystem/permission errors are swallowed silently).
"""
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time

MAX_AGE_SECONDS = 24 * 3600
MAX_TOTAL_BYTES = 200 * 1024 * 1024
EMPTY_ARTIFACT_AGE_SECONDS = 3600
DATA_ROOT = Path(os.environ.get("MCL_DATA_DIR") or (Path.home() / ".local/share/mac-control-lanes"))
# Lexical path on purpose: a symlinked root must be refused, not followed (see prune_browser_output).
BROWSER_OUTPUT_ROOT = DATA_ROOT / "browser-output"


def temp_roots():
    roots = []
    seen = set()
    candidates = [os.environ.get("TMPDIR"), tempfile.gettempdir(), "/tmp"]
    try:
        p = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
                           capture_output=True, text=True, timeout=2)
        if p.returncode == 0 and p.stdout.strip():
            candidates.append(p.stdout.strip())
    except Exception:
        pass
    for c in candidates:
        if not c:
            continue
        try:
            r = Path(c).resolve()
            if r.is_dir() and str(r) not in seen:
                seen.add(str(r))
                roots.append(r)
        except Exception:
            pass
    return roots


def is_within(child: Path, root: Path) -> bool:
    try:
        child.resolve().relative_to(root)
        return True
    except Exception:
        return False


def prune_browser_output(lane_name=None, root=None):
    root = Path(root) if root is not None else BROWSER_OUTPUT_ROOT
    # Refuse a symlinked root before resolving anything, so redirecting browser-output elsewhere
    # can never make the pruner delete files in the link's target.
    if root.is_symlink() or not root.is_dir():
        return
    BROWSER_OUTPUT_ROOT_R = root.resolve()
    now = time.time()
    uid = os.getuid()
    cutoff = now - MAX_AGE_SECONDS

    remaining = []
    lane_dir = (BROWSER_OUTPUT_ROOT_R / lane_name) if lane_name else None
    for dirpath, dirnames, filenames in os.walk(BROWSER_OUTPUT_ROOT_R, topdown=False, followlinks=False):
        dp = Path(dirpath)
        if not is_within(dp, BROWSER_OUTPUT_ROOT_R):
            continue
        in_lane_or_root = (
            lane_dir is None
            or dp == BROWSER_OUTPUT_ROOT_R
            or dp == lane_dir
            or is_within(dp, lane_dir)
        )
        for fn in filenames:
            fp = dp / fn
            try:
                st = fp.lstat()
                if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
                    continue
                if in_lane_or_root and st.st_mtime < cutoff:
                    fp.unlink()
                    continue
                remaining.append((st.st_mtime, st.st_size, fp))
            except OSError:
                pass
        if dp != BROWSER_OUTPUT_ROOT_R:
            try:
                if not any(dp.iterdir()):
                    dp.rmdir()
            except OSError:
                pass

    total = sum(sz for _, sz, _ in remaining)
    if total > MAX_TOTAL_BYTES:
        remaining.sort(key=lambda x: x[0])
        for _, sz, fp in remaining:
            if total <= MAX_TOTAL_BYTES:
                break
            try:
                fp.unlink()
                total -= sz
            except OSError:
                pass


def open_artifact_paths():
    """Return set of paths held open by running node/Python processes matching playwright-artifacts-."""
    held = set()
    try:
        p = subprocess.run(
            ["/usr/sbin/lsof", "-nP", "-Fn", "-c", "node", "-c", "Python"],
            capture_output=True, text=True, timeout=8,
        )
        if p.returncode in (0, 1):
            for line in p.stdout.splitlines():
                if line.startswith("n") and "playwright-artifacts-" in line:
                    held.add(line[1:])
        else:
            return None
    except Exception:
        return None
    return held


def prune_empty_playwright_artifacts():
    now = time.time()
    uid = os.getuid()
    cutoff = now - EMPTY_ARTIFACT_AGE_SECONDS
    candidates = []
    for root in temp_roots():
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if not entry.name.startswith("playwright-artifacts-"):
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                        if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
                            continue
                        if st.st_mtime >= cutoff:
                            continue
                        with os.scandir(entry.path) as sub:
                            if any(True for _ in sub):
                                continue
                        candidates.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass

    if not candidates:
        return
    held = open_artifact_paths()
    if held is None:
        return
    for path in candidates:
        if any(h == path or h.startswith(path + "/") for h in held):
            continue
        try:
            os.rmdir(path)
        except OSError:
            pass


def prune_peekaboo_observations():
    now = time.time()
    uid = os.getuid()
    cutoff = now - MAX_AGE_SECONDS
    for root in temp_roots():
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if not (entry.name.startswith("peekaboo-observation-") and entry.name.endswith(".png")):
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
                            continue
                        if st.st_mtime < cutoff:
                            os.unlink(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    lane = sys.argv[2] if len(sys.argv) > 2 else None
    try:
        if mode == "chrome":
            prune_browser_output(lane)
            prune_empty_playwright_artifacts()
        elif mode == "peekaboo":
            prune_peekaboo_observations()
    except Exception:
        pass


if __name__ == "__main__":
    main()
