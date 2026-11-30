import importlib.util
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import helper_client  # noqa: E402


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SRC / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


install_mod = _load("install_mod_helper", "install.py")


class LanesHelperTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()

    def _make_fake_helper_src(self):
        hdir = self.root / "helper"
        hdir.mkdir()
        (hdir / "LanesHelper.swift").write_text("// swift v1\n", encoding="utf-8")
        (hdir / "LanesHelper.m").write_text("// objc v1\n", encoding="utf-8")
        (hdir / "Info.plist").write_text("<plist/>", encoding="utf-8")
        (hdir / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        return hdir

    def test_helper_source_hash_skip_preserves_signed_app_and_rebuilds_on_change(self):
        hdir = self._make_fake_helper_src()
        ddir = self.root / "data"
        cdir = self.root / "conf"
        ddir.mkdir()
        cdir.mkdir()
        app = ddir / "Lanes Helper.app"
        exe = app / "Contents/MacOS/LanesHelper"
        plist = self.root / "LaunchAgents" / "com.mac-control-lanes.helper.plist"
        sock = cdir / "helper.sock"

        calls = []

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if len(cmd) >= 2 and str(cmd[1]).endswith("build.sh"):
                exe.parent.mkdir(parents=True, exist_ok=True)
                exe.write_bytes(b"fake-binary")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        # First install: builds helper and writes source hash.
        res1 = install_mod.install_helper(
            helper_dir=hdir,
            data_dir=ddir,
            config_dir=cdir,
            helper_app=app,
            helper_plist=plist,
            helper_socket=sock,
            runner=fake_runner,
            status_fn=lambda: {"ok": True, "trusted": True},
        )
        self.assertTrue(res1["installed"])
        self.assertTrue(res1["rebuilt"])
        self.assertTrue(res1["trusted"])
        self.assertTrue(any("build.sh" in str(c) for c in calls))
        hash_file = ddir / ".lanes-helper-source-sha256"
        self.assertTrue(hash_file.is_file())
        self.assertEqual(stat.S_IMODE(hash_file.stat().st_mode), 0o600)

        # Second install with unchanged source: MUST skip build.sh and launchctl reload!
        calls.clear()
        res2 = install_mod.install_helper(
            helper_dir=hdir,
            data_dir=ddir,
            config_dir=cdir,
            helper_app=app,
            helper_plist=plist,
            helper_socket=sock,
            runner=fake_runner,
            status_fn=lambda: {"ok": True, "trusted": True},
        )
        self.assertTrue(res2["installed"])
        self.assertFalse(res2["rebuilt"])
        self.assertTrue(res2["trusted"])
        self.assertEqual(calls, [])

        # Modify a helper source file: MUST rebuild and update stored hash!
        (hdir / "LanesHelper.swift").write_text("// swift v2\n", encoding="utf-8")
        res3 = install_mod.install_helper(
            helper_dir=hdir,
            data_dir=ddir,
            config_dir=cdir,
            helper_app=app,
            helper_plist=plist,
            helper_socket=sock,
            runner=fake_runner,
            status_fn=lambda: {"ok": True, "trusted": False},
        )
        self.assertTrue(res3["installed"])
        self.assertTrue(res3["rebuilt"])
        self.assertFalse(res3["trusted"])
        self.assertTrue(any("build.sh" in str(c) for c in calls))
        self.assertEqual(hash_file.read_text(encoding="utf-8").strip(), install_mod.helper_source_hash(hdir))

    def test_helper_client_unix_socket_protocol(self):
        sock_path = Path(tempfile.mkdtemp(prefix="mclh-", dir="/tmp")) / "h.sock"
        self.addCleanup(lambda: (sock_path.unlink(missing_ok=True), sock_path.parent.rmdir()))

        received = []
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(sock_path))
        srv.listen(4)
        self.addCleanup(srv.close)

        def serve():
            for _ in range(4):
                conn, _ = srv.accept()
                with conn:
                    buf = b""
                    while b"\n" not in buf:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        buf += chunk
                    req = json.loads(buf.decode("utf-8"))
                    received.append(req)
                    if req["op"] == "status":
                        resp = {"ok": True, "trusted": True, "pid": os.getpid()}
                    elif req["op"] == "enable-ax":
                        resp = {"ok": True, "cached": False, "pid": req["pid"]}
                    elif req["op"] == "click":
                        resp = {"ok": True, "pid": req["pid"], "windowId": req["windowId"]}
                    else:
                        resp = {"ok": True, "typed": len(req.get("text", ""))}
                    conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))

        t = threading.Thread(target=serve, daemon=True)
        t.start()

        self.assertTrue(helper_client.is_trusted(sock_path))
        self.assertTrue(helper_client.enable_ax(1234, sock_path=sock_path)["ok"])
        self.assertTrue(helper_client.click(1234, 56, 100, 200, sock_path=sock_path)["ok"])
        self.assertEqual(helper_client.type_text(1234, "hello", window_id=56, sock_path=sock_path)["typed"], 5)
        t.join(timeout=3)
        self.assertEqual([r["op"] for r in received], ["status", "enable-ax", "click", "type"])


if __name__ == "__main__":
    unittest.main()
