"""Run via live-staging-test.sh. No installation, permission prompt, remote service or VM boot."""

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bundle
import staging_chrome
import staging_desktop
from staging_transport import Failure, require


def environment(root):
    folders = {name: root / name for name in ("home", "tmp", "config", "data", "state", "cache")}
    for path in folders.values():
        path.mkdir(mode=0o700)
    return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "HOME": str(folders["home"]),
            "CFFIXED_USER_HOME": str(folders["home"]), "TMPDIR": str(folders["tmp"]) + "/",
            **{var: str(folders[name]) for var, name in (("MCL_STATE_DIR", "state"), ("MCL_CONFIG_DIR", "config"),
               ("MCL_DATA_DIR", "data"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
               ("XDG_STATE_HOME", "state"), ("XDG_CACHE_HOME", "cache"))}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build_dir", type=Path, nargs="?", default=bundle.ROOT / "out/dev", help="marked build output directory (default: out/dev)")
    chrome = parser.add_mutually_exclusive_group()
    chrome.add_argument("--chrome", action="store_true", help="require Chrome 158+ (default: test when installed)")
    chrome.add_argument("--no-chrome", action="store_true", help="skip headless Chrome")
    parser.add_argument("--desktop", action="store_true", help="opt in to a disposable background TextEdit window when the broker has both grants")
    args = parser.parse_args()
    os.umask(0o077)
    rows = []

    def check(name, operation):
        try:
            detail = operation()
            rows.append(("PASS", name, detail or "ok"))
            return True
        except staging_desktop.Skip as exc:
            rows.append(("SKIP", name, str(exc)))
        except (Failure, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, SystemExit) as exc:
            rows.append(("FAIL", name, str(exc)))
        return False

    def skip(name, reason):
        rows.append(("SKIP", name, reason))

    def tests(root):
        env, out = environment(root), args.build_dir.resolve()
        manifest = {}

        def integrity():
            nonlocal app
            mode = (out / ".mcl-build-root").read_text().strip()
            require(mode in ("dev", "release"), "Not a marked build output")
            app = out / ("MacControlLanes Dev.app" if mode == "dev" else "MacControlLanes.app")
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", app], check=True, timeout=25)
            subprocess.run(["/usr/bin/python3", "-IB", Path(bundle.__file__), "check-manifest", out, app], check=True, timeout=40)
            manifest.update(json.loads((out / "manifest.json").read_bytes()))
            return f"{manifest['bundleID']} {manifest['version']} build {manifest['build']}; signatures and hashes verified"

        app = None
        trusted = check("Bundle", integrity)

        def health(name, *options):
            path = app / "Contents" / ("MacOS" if name == "MacControlLanes" else "Helpers") / name
            completed = subprocess.run([path, *options], cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=35)
            result = json.loads(completed.stdout)
            require(result.get("ok") is True, name + " did not report success")
            return result

        for name in ("lanesctl", "MacControlLanes", "lanes-login", "lanes-vm", "doctor --json"):
            if not trusted:
                skip(name, "bundle integrity not verified")
            elif name == "lanes-vm":
                if not manifest["withVM"]:
                    skip(name, "VM helper not included in this build")
                    continue

                def vm():
                    result = health("lanes-vm", "--self-test")
                    require(type(result.get("virtualizationSupported")) is bool and result.get("vmBooted") is False, "Missing VZ capability evidence")
                    if not result["virtualizationSupported"]:
                        raise staging_desktop.Skip("Self-test passed; VZVirtualMachine.isSupported=false; no guest booted")
                    return "VZVirtualMachine.isSupported=true; no guest booted"
                check(name, vm)
            elif name == "doctor --json":
                def doctor():
                    checks = health("lanesctl", "doctor", "--json")["checks"]
                    require(checks and all(item["status"] != "error" for item in checks), "Doctor reported an error")
                    return "isolated staging config; warnings: " + (", ".join(item["name"] for item in checks if item["status"] == "warning") or "none")
                check(name, doctor)
            else:
                def self_test():
                    health(name, "--self-test")
                    return "--self-test"
                check(name, self_test)

        binary = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        if not trusted:
            skip("Chrome CDP", "bundle integrity not verified")
        elif args.no_chrome:
            skip("Chrome CDP", "disabled with --no-chrome")
        elif binary.is_file():
            check("Chrome CDP", lambda: staging_chrome.run(binary, root, env))
        elif args.chrome:
            rows.append(("FAIL", "Chrome CDP", "Required Chrome installation not found: " + str(binary)))
        else:
            skip("Chrome CDP", "Google Chrome not installed (use --chrome to require it)")
        if args.desktop and trusted:
            check("Desktop MCP", lambda: staging_desktop.run(app, manifest["bundleID"], root, env))
        else:
            skip("Desktop MCP", "requires --desktop" if not args.desktop else "bundle integrity not verified")

    def interrupted(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupted)
    try:
        with tempfile.TemporaryDirectory(prefix="mcl-s-", dir="/tmp") as name:
            tests(Path(name))
    except KeyboardInterrupt:
        rows.append(("FAIL", "staging", "interrupted"))
    print("\nResult  Check              Evidence / next step")
    for state, name, detail in rows:
        print(f"{state:6}  {name:17}  {detail}")
    print("  ".join(f"{sum(row[0] == state for row in rows)} {state}" for state in ("PASS", "SKIP", "FAIL")))
    return int(any(row[0] == "FAIL" for row in rows))


if __name__ == "__main__":
    sys.exit(main())
