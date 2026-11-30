"""Paths and the per-Mac lane registry. No browser discovery or GUI access."""
import os
import re
import tempfile
import tomllib
from pathlib import Path

HOME = Path.home()
DATA = Path(os.environ.get("MCL_DATA_DIR") or (HOME / ".local/share/mac-control-lanes"))
CONF = Path(os.environ.get("MCL_CONFIG_DIR") or (HOME / ".config/mac-control-lanes"))
CONFIG = CONF / "config.toml"
RELEASES = DATA / "releases"
CURRENT = DATA / "current"
SRC = Path(__file__).resolve().parent
BIN = DATA / "bin"
TOKENS = CONF / "chrome-tokens"
CHROME = HOME / "Library/Application Support/Google/Chrome"
PEEK_VERSION = "4.9.10"
PEEK = DATA / f"peekaboo-{PEEK_VERSION}"
APP = PEEK / "Peekaboo.app"
DEPS = DATA / "deps"
DEFAULT_REPO = "TheMakerOfWorlds/mac-control-lanes"
LAUNCHD_LABEL = "com.mac-control-lanes.autoupdate"
LAUNCHD_PLIST = HOME / "Library/LaunchAgents" / f"{LAUNCHD_LABEL}.plist"
ID = re.compile(r"[a-z][a-z0-9-]{0,31}")
HOST = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")
REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")


def load(path=CONFIG):
    with path.open("rb") as stream:
        cfg = tomllib.load(stream)
    if cfg.get("engine", "patchright") not in {"patchright", "playwright"}:
        raise ValueError("engine must be patchright or playwright")
    repo = cfg.get("repo", DEFAULT_REPO)
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        raise ValueError("repo must be in owner/name format")
    seen = set()
    for key, profile in cfg.get("profiles", {}).items():
        folder = profile["directory"]
        if not ID.fullmatch(key) or not re.fullmatch(r"Default|Profile [0-9]+", folder):
            raise ValueError("Use a lowercase lane ID and a Chrome Default or Profile N directory")
        if folder in seen:
            raise ValueError(f"Duplicate Chrome directory: {folder}")
        seen.add(folder)
        for field in ("label", "account", "use"):
            if not isinstance(profile.get(field, ""), str):
                raise ValueError(f"{key}.{field} must be a string")
    for key, remote in cfg.get("remotes", {}).items():
        if not ID.fullmatch(key) or not HOST.fullmatch(remote["ssh_host"]):
            raise ValueError("Remote host must be a valid SSH config alias")
        if not isinstance(remote.get("desktop", True), bool):
            raise ValueError("Remote desktop must be true or false")
        profiles = remote.get("profiles", [])
        if not isinstance(profiles, list) or not all(ID.fullmatch(p) for p in profiles):
            raise ValueError("Remote profiles must be a list of lane IDs")
        timeout = remote.get("timeout", 10)
        if type(timeout) is not int or not 1 <= timeout <= 60:
            raise ValueError("SSH timeout must be 1 through 60 seconds")
    return cfg


def lanes(cfg):
    result = {}

    def add(name, program, *args):
        if name in result:
            raise ValueError(f"Duplicate server name: {name}")
        result[name] = {"command": str(BIN / program), "args": list(args)}

    add("peekaboo", "agent-desktop-mcp")
    for key in cfg.get("profiles", {}):
        add(f"chrome-{key}", "agent-chrome-mcp", key)
    for key, remote in cfg.get("remotes", {}).items():
        if remote.get("desktop", True):
            add(f"peekaboo-{key}", "agent-remote-mcp", key, "desktop")
        for profile in remote.get("profiles", []):
            add(f"chrome-{key}-{profile}", "agent-remote-mcp", key, "chrome", profile)
    return result


def atomic_write(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as target:
            os.fchmod(target.fileno(), mode)
            target.write(data)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)
