"""Store a profile's extension key entered at a private terminal prompt."""
import getpass
import re
import sys
import warnings

from settings import TOKENS, atomic_write, load


def pair(key):
    profile = load()["profiles"][key]
    folder = profile["directory"]
    if not sys.stdin.isatty():
        raise SystemExit("Run pair in a terminal for hidden input")
    warnings.simplefilter("error", getpass.GetPassWarning)
    token = getpass.getpass(f"Extension token for {profile.get('label', key)} ({folder}): ").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{43}", token):
        raise SystemExit("Expected the extension's 43-character pairing token")
    atomic_write(TOKENS / folder, token.encode())
    print("Pairing token stored with mode 0600.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: pair-chrome LANE_ID")
    pair(sys.argv[1])
