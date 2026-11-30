"""Store a profile's extension key entered at a private terminal prompt."""
import getpass
import re
import sys
import warnings

from settings import atomic_write, load, resolved_paths

TOKEN_PREFIX = "PLAYWRIGHT_MCP_EXTENSION_TOKEN="
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")


def normalize_token(raw):
    text = (raw or "").strip()
    if text.startswith(TOKEN_PREFIX):
        text = text[len(TOKEN_PREFIX) :].strip()
        if len(text) >= 2 and text[0] == text[-1] and text[0] in ("'", '"'):
            text = text[1:-1].strip()
    return text if TOKEN_RE.fullmatch(text) else None


def pair(key):
    cfg = load()
    profile = cfg["profiles"][key]
    folder = profile["directory"]
    if not sys.stdin.isatty():
        raise SystemExit("Run pair in a terminal for hidden input")
    warnings.simplefilter("error", getpass.GetPassWarning)
    raw = getpass.getpass(f"Extension token for {profile.get('label', key)} ({folder}): ")
    token = normalize_token(raw)
    if not token:
        raise SystemExit("Expected the extension's 43-character pairing token")
    tokens_dir = resolved_paths(cfg)["tokens_dir"]
    atomic_write(tokens_dir / folder, token.encode())
    print("Pairing token stored with mode 0600.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: pair-chrome LANE_ID")
    pair(sys.argv[1])
