"""Automated Playwright Extension installation and pairing via Peekaboo CLI."""
import argparse
import os
import re
import stat
import subprocess
import sys
import time
from pathlib import Path

from settings import BIN, CHROME, CONFIG, HOME, atomic_write, load, resolved_paths

EXT_ID = "mmlmfjhmonkocbjadbfplnigmagldckm"
STORE_URL = f"https://chromewebstore.google.com/detail/{EXT_ID}"
MANAGE_URL = f"chrome-extension://{EXT_ID}/manage.html"
TOKEN_PREFIX = "PLAYWRIGHT_MCP_EXTENSION_TOKEN="
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
COPY_BUTTON_QUERIES = ("Copy", "Copy token", "Copy to clipboard")


def parse_extension_token(raw):
    """Validate and normalize a Playwright Extension pairing token.

    Accepts either the bare 43-character token or
    `PLAYWRIGHT_MCP_EXTENSION_TOKEN=<43-char-token>`.
    Never raises with or prints the raw clipboard text.
    """
    if isinstance(raw, bytes):
        text = raw.decode("utf-8", errors="ignore")
    elif isinstance(raw, str):
        text = raw
    else:
        return None
    for line in (text.strip(), *(part.strip() for part in text.splitlines())):
        if not line:
            continue
        candidate = line
        if candidate.startswith(TOKEN_PREFIX):
            candidate = candidate[len(TOKEN_PREFIX) :].strip()
            if len(candidate) >= 2 and candidate[0] == candidate[-1] and candidate[0] in ("'", '"'):
                candidate = candidate[1:-1].strip()
        if TOKEN_RE.fullmatch(candidate):
            return candidate
    return None


def _default_read_clipboard():
    res = subprocess.run(["/usr/bin/pbpaste"], capture_output=True, check=False)
    return res.stdout if res.returncode == 0 else b""


def _default_write_clipboard(data):
    subprocess.run(["/usr/bin/pbcopy"], input=data, check=False)


class ClipboardGuard:
    """Back up the user's clipboard on enter, clear it, and always restore on exit."""

    def __init__(self, read_fn=_default_read_clipboard, write_fn=_default_write_clipboard):
        self._read_fn = read_fn
        self._write_fn = write_fn
        self._backup = b""

    def __enter__(self):
        self._backup = self._read_fn()
        self._write_fn(b"")
        return self

    def read(self):
        return self._read_fn()

    def __exit__(self, exc_type, exc, tb):
        self._write_fn(self._backup)
        return False


def extension_installed(directory, chrome_dir=CHROME):
    ext_root = chrome_dir / directory / "Extensions" / EXT_ID
    return any(ext_root.glob("*/manifest.json"))


def token_file_valid(token_path):
    """Check whether a mode-0600 owned non-empty token file exists without reading it."""
    if not token_path.exists() or token_path.is_symlink():
        return False
    info = token_path.lstat()
    return (
        stat.S_ISREG(info.st_mode)
        and stat.S_IMODE(info.st_mode) == 0o600
        and info.st_uid == os.getuid()
        and info.st_size > 0
    )


class StepFailure(RuntimeError):
    def __init__(self, step, detail):
        super().__init__(detail)
        self.step = step
        self.detail = detail


def _peekaboo_base(paths):
    cmd = [str(paths["peekaboo_cli"])]
    sock = HOME / "Library/Application Support/Peekaboo/bridge.sock"
    if sock.is_socket():
        cmd.extend(["--bridge-socket", str(sock)])
    return cmd


def _run_step(step, cmd, runner=subprocess.run, timeout=30):
    try:
        res = runner(cmd, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise StepFailure(step, str(exc)) from None
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or f"exit status {res.returncode}").strip().splitlines()
        raise StepFailure(step, detail[-1] if detail else f"exit status {res.returncode}")
    return res


def _open_chrome_tab(directory, url, runner=subprocess.run):
    _run_step(
        "open-chrome-tab",
        ["/usr/bin/open", "-na", "Google Chrome", "--args", f"--profile-directory={directory}", url],
        runner=runner,
        timeout=15,
    )


def _close_tabs(paths, count, runner=subprocess.run, sleep_fn=time.sleep):
    base = _peekaboo_base(paths)
    for _ in range(count):
        runner(
            [*base, "press", "cmd+w", "--app", "Google Chrome", "--foreground"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        sleep_fn(0.3)


def _fallback_pair(key, profile, step, detail):
    directory = profile["directory"]
    label = profile.get("label") or key
    print(f"WARN {key} ({directory}): automated step '{step}' failed ({detail}).")
    print(f"     Manual fallback: open {MANAGE_URL} in \"{label}\" ({directory}) and copy the token.")
    if sys.stdin.isatty():
        pair_bin = BIN / "pair-chrome"
        if pair_bin.is_file() and os.access(pair_bin, os.X_OK):
            subprocess.run([str(pair_bin), key], check=False)
            return
        save_script = Path(__file__).resolve().parent / "save-chrome-token.py"
        subprocess.run([sys.executable, "-E", "-s", "-B", str(save_script), key], check=False)
    else:
        print(f"     Run manually: {BIN / 'pair-chrome'} {key}")


def bootstrap_profile(
    key,
    profile,
    paths,
    *,
    chrome_dir=CHROME,
    runner=subprocess.run,
    sleep_fn=time.sleep,
    read_clipboard=_default_read_clipboard,
    write_clipboard=_default_write_clipboard,
    fallback_fn=_fallback_pair,
):
    directory = profile["directory"]
    token_path = paths["tokens_dir"] / directory
    has_ext = extension_installed(directory, chrome_dir)
    has_tok = token_file_valid(token_path)
    if has_ext and has_tok:
        print(f"SKIP {key} ({directory}): extension and pairing token already present.")
        return "skipped"

    base = _peekaboo_base(paths)
    opened_tabs = 0
    try:
        if not has_ext:
            _open_chrome_tab(directory, STORE_URL, runner=runner)
            opened_tabs += 1
            sleep_fn(3.0)
            _run_step(
                "click-add-to-chrome",
                [*base, "click", "Add to Chrome", "--app", "Google Chrome", "--foreground", "--wait-for", "10s"],
                runner=runner,
                timeout=20,
            )
            sleep_fn(1.5)
            _run_step(
                "click-add-extension",
                [*base, "click", "Add extension", "--app", "Google Chrome", "--foreground", "--wait-for", "10s"],
                runner=runner,
                timeout=20,
            )
            deadline = time.monotonic() + 25.0
            while not extension_installed(directory, chrome_dir):
                if time.monotonic() >= deadline:
                    raise StepFailure("wait-extension-install", "extension files did not appear in Chrome profile")
                sleep_fn(1.0)

        _open_chrome_tab(directory, MANAGE_URL, runner=runner)
        opened_tabs += 1
        sleep_fn(2.0)

        with ClipboardGuard(read_fn=read_clipboard, write_fn=write_clipboard) as clip:
            clicked = False
            last_err = None
            for query in COPY_BUTTON_QUERIES:
                try:
                    _run_step(
                        "click-copy-token",
                        [*base, "click", query, "--app", "Google Chrome", "--foreground", "--wait-for", "5s"],
                        runner=runner,
                        timeout=15,
                    )
                    clicked = True
                    break
                except StepFailure as err:
                    last_err = err
            if not clicked:
                raise last_err or StepFailure("click-copy-token", "Copy button not found")

            sleep_fn(0.5)
            token = parse_extension_token(clip.read())
            if not token:
                raise StepFailure("validate-token", "clipboard did not contain a valid 43-character extension token")
            atomic_write(token_path, token.encode("ascii"), 0o600)

        print(f"OK   {key} ({directory}): extension paired and token saved with mode 0600.")
        return "ok"
    except StepFailure as err:
        fallback_fn(key, profile, err.step, err.detail)
        return "fallback"
    finally:
        if opened_tabs:
            _close_tabs(paths, opened_tabs, runner=runner, sleep_fn=sleep_fn)


def bootstrap_all(cfg=None, profile_keys=None, dry_run=False, chrome_dir=CHROME):
    cfg = cfg if cfg is not None else load(CONFIG)
    paths = resolved_paths(cfg)
    profiles = cfg.get("profiles", {})
    if not profiles:
        print("No Chrome profiles configured in config.toml.")
        return 0

    selected = list(profile_keys) if profile_keys else list(profiles.keys())
    for key in selected:
        if key not in profiles:
            raise ValueError(f"Unknown Chrome profile ID: {key}")

    pending = []
    for key in selected:
        directory = profiles[key]["directory"]
        if extension_installed(directory, chrome_dir) and token_file_valid(paths["tokens_dir"] / directory):
            print(f"SKIP {key} ({directory}): extension and pairing token already present.")
        else:
            pending.append(key)

    if not pending:
        print("All configured Chrome profiles already have the extension and pairing token.")
        return 0

    if dry_run:
        print(f"Would bootstrap {len(pending)} Chrome profile(s): {', '.join(pending)}")
        return 0

    if not os.access(paths["peekaboo_cli"], os.X_OK):
        raise ValueError(f"Peekaboo CLI not executable at {paths['peekaboo_cli']}. Run ./install.sh first.")

    print(
        f"Bootstrapping Chrome extension for {len(pending)} profile(s) "
        f"— this takes over the screen for ~1 min per profile."
    )
    failures = 0
    for key in pending:
        status = bootstrap_profile(key, profiles[key], paths, chrome_dir=chrome_dir)
        if status != "ok":
            failures += 1
    return 0 if failures == 0 else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description="Automate Playwright Extension install and pairing via Peekaboo")
    parser.add_argument("--dry-run", action="store_true", help="Show which profiles need bootstrapping without acting")
    parser.add_argument("profiles", nargs="*", help="Specific profile IDs to bootstrap (defaults to all)")
    args = parser.parse_args(argv)
    os.umask(0o077)
    return bootstrap_all(profile_keys=args.profiles or None, dry_run=args.dry_run)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, KeyError, ValueError) as error:
        raise SystemExit(str(error))
