"""Resolve a launcher using only the owning Mac's configuration."""
import json
import os
import stat
import subprocess
import sys
import time
from pathlib import Path

from settings import CHROME, DATA, DEFAULT_REPO, DEPS, SRC, atomic_write, lanes, load, resolved_paths


def current_extension_token(profile_dir):
    """The Playwright Extension's current pairing token from the profile's Local Storage, or None."""
    try:
        from chrome_leveldb import read_extension_auth_token

        return read_extension_auth_token(profile_dir)
    except Exception:
        return None


def bridge_accepts(path):
    if not path.is_socket():
        return False
    import socket as _socket

    try:
        with _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM) as sock:
            sock.settimeout(0.5)
            sock.connect(str(path))
        return True
    except OSError:
        return False


def python(script):
    return [sys.executable, "-E", "-s", "-B", str(SRC / script)]


def run_pruner(*args):
    pruner = SRC / "prune-agent-output.py"
    if pruner.is_file():
        try:
            subprocess.run(
                python("prune-agent-output.py") + list(args),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=10,
                check=False,
            )
        except Exception:
            pass


def run(kind, args):
    os.umask(0o077)
    cfg = load(strict=False)  # an invalid entry for another lane must not stop this one
    paths = resolved_paths(cfg)
    os.environ["MCL_REPO"] = cfg.get("repo", DEFAULT_REPO)
    os.environ["MCL_DATA_DIR"] = str(DATA)
    os.environ["MCL_LOCK_DIR"] = str(paths["locks_dir"])
    os.environ["MCL_MCP_CACHE_DIR"] = str(paths["mcp_cache_dir"])
    os.environ["MCL_REMOTE_CACHE_DIR"] = str(paths["remote_cache_dir"])
    if kind == "remote":
        remote = cfg["remotes"][args[0]]
        if list(args) not in [s["args"] for s in lanes(cfg).values()]:
            raise ValueError("Unknown remote lane")
        os.environ.update(
            AGENT_REMOTE_LABEL=remote.get("label", args[0]),
            AGENT_REMOTE_TIMEOUT=str(remote.get("timeout", 10)),
        )
        remote_bin = ".local/share/mac-control-lanes/bin/agent-" + args[1] + "-mcp"
        command = python("ssh-mcp-client.py") + [remote["ssh_host"], remote_bin, *args[2:]]
    elif kind == "desktop" and not args:
        run_pruner("peekaboo")
        # The backend is started lazily (and again after each idle stop) through "desktop-backend",
        # so the bridge check below runs at every start, not once per client session.
        command = python("serialized-mcp.py") + [
            "peekaboo", "--peekaboo", "--", *python("launch.py"), "desktop-backend",
        ]
    elif kind == "desktop-backend" and not args:
        socket = Path.home() / "Library/Application Support/Peekaboo/bridge.sock"
        if not bridge_accepts(socket):
            # Missing or stale (the bridge app quit): start it in the background and give it a few
            # seconds. `peekaboo mcp` only uses the bridge (which holds Screen Recording) when pinned.
            subprocess.Popen(["/usr/bin/open", "-g", "-a", str(paths["peekaboo_app"])],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            deadline = time.monotonic() + 5
            while not bridge_accepts(socket) and time.monotonic() < deadline:
                time.sleep(0.2)
            if bridge_accepts(socket):
                time.sleep(1.5)  # the freshly started host accepts before it is ready to serve
        pin = ["--bridge-socket", str(socket)] if bridge_accepts(socket) else []
        command = [
            str(paths["peekaboo_cli"]), "mcp", *pin,
            "--allow-foreground", "--allow-temporary-clipboard",
        ]
    elif kind == "chrome" and len(args) == 1:
        profile = cfg["profiles"][args[0]]
        directory = profile["directory"]
        if not (CHROME / directory).is_dir():
            raise ValueError(f"Chrome profile directory does not exist: {directory}")
        env = os.environ
        env.update(
            AGENT_CHROME_PROFILE_DIR=directory,
            AGENT_CHROME_PROFILE_LABEL=profile.get("label", args[0]),
            AGENT_CHROME_PROFILE_ACCOUNT=profile.get("account", ""),
            AGENT_CHROME_PROFILE_USE_HINT=profile.get("use", ""),
        )
        env.pop("PLAYWRIGHT_MCP_EXTENSION_TOKEN", None)
        token = paths["tokens_dir"] / directory
        saved = None
        if token.exists():
            st = token.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or stat.S_IMODE(st.st_mode) != 0o600:
                raise ValueError("Pairing token must be an owned regular file with mode 0600")
            saved = token.read_text().strip()
        live = current_extension_token(CHROME / directory)
        if live and live != saved:
            # Extension installed after setup, or its token was rotated: pair automatically.
            try:
                atomic_write(token, live.encode("ascii"), 0o600)
            except OSError:
                pass
            saved = live
        if saved:
            env["PLAYWRIGHT_MCP_EXTENSION_TOKEN"] = saved
        lock_name = "chrome-" + directory.replace(" ", "-")
        output = DATA / "browser-output" / lock_name
        output.mkdir(mode=0o700, parents=True, exist_ok=True)
        run_pruner("chrome", lock_name)
        modules = DEPS / "node_modules"
        if cfg.get("engine", "patchright") == "patchright":
            core = modules / "patchright-core/lib"
            entry = core / "entry/mcp.js"
            extra = ["--output-max-size", "209715200"]
            env["PWTEST_EXTENSION_BACKGROUND"] = "true"
        else:
            core = modules / "playwright-core/lib"
            entry = modules / "@playwright/mcp/cli.js"
            extra = ["--background"]
        env["AGENT_CHROME_CORE_LIB"] = str(core)
        node = json.loads((DATA / "runtime.json").read_text())["node"]
        command = python("serialized-mcp.py") + [
            lock_name, "--chrome", "--",
            node, "--require", str(SRC / "chrome-tab-janitor.cjs"), str(entry),
            "--extension", "--profile-dir-name", directory, "--caps", "vision,pdf,devtools",
            "--output-dir", str(output), *extra,
        ]
    else:
        raise ValueError("Unknown launcher or incorrect arguments")
    os.execv(command[0], command)


if __name__ == "__main__":
    try:
        run(sys.argv[1], sys.argv[2:])
    except (KeyError, OSError, IndexError, ValueError) as exc:
        raise SystemExit(str(exc))
