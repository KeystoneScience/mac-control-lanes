"""Store a profile's extension key (harvested from LevelDB, with manual prompt fallback)."""
import getpass
import subprocess
import sys
import time
import warnings

from chrome_leveldb import EXT_ID, normalize_token, read_extension_auth_token
from settings import CHROME, atomic_write, load, resolved_paths

MANAGE_URL = f"chrome-extension://{EXT_ID}/manage.html"


def harvest_token(folder, *, chrome_dir=CHROME, runner=subprocess.run, sleep_fn=time.sleep, timeout=10.0):
    """Read auth-token from LevelDB; if absent, open manage.html in background and poll."""
    profile_dir = chrome_dir / folder
    token = read_extension_auth_token(profile_dir)
    if token:
        return token, False

    runner(
        ["/usr/bin/open", "-g", "-na", "Google Chrome", "--args", f"--profile-directory={folder}", MANAGE_URL],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        sleep_fn(0.5)
        token = read_extension_auth_token(profile_dir)
        if token:
            return token, True
    return None, True


def pair(key):
    cfg = load()
    profile = cfg["profiles"][key]
    folder = profile["directory"]
    tokens_dir = resolved_paths(cfg)["tokens_dir"]

    token, opened = harvest_token(folder)
    if token:
        atomic_write(tokens_dir / folder, token.encode("ascii"), 0o600)
        print("Pairing token harvested from Chrome LevelDB and stored with mode 0600.")
        if opened:
            print("Opened the extension's manage page in the background to create the token; you can close that tab.")
        return

    if not sys.stdin.isatty():
        raise SystemExit("Automatic LevelDB token harvest failed; run pair-chrome in a terminal for manual fallback")
    warnings.simplefilter("error", getpass.GetPassWarning)
    raw = getpass.getpass(f"Extension token for {profile.get('label', key)} ({folder}): ")
    token = normalize_token(raw)
    if not token:
        raise SystemExit("Expected the extension's 43-character pairing token")
    atomic_write(tokens_dir / folder, token.encode("ascii"), 0o600)
    print("Pairing token stored with mode 0600.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: pair-chrome LANE_ID")
    pair(sys.argv[1])
