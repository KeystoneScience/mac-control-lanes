import contextlib
import importlib.util
import io
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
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
doctor_mod = _load("doctor_mod_helper", "doctor.py")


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

    def test_compiled_helper_fast_type_disconnect_and_window_errors(self):
        if sys.platform != "darwin" or not (shutil.which("clang") or shutil.which("swiftc")):
            self.skipTest("macOS compiler required")
        build_dir = self.root / "helper-build"
        build_dir.mkdir()
        subprocess.run(
            ["/bin/sh", str(ROOT / "helper/build.sh"), str(build_dir)],
            check=True,
            capture_output=True,
            text=True,
            # Ad-hoc: tests must not depend on the login keychain (locked over SSH / in CI).
            env=dict(os.environ, MCL_HELPER_SIGN_IDENTITY="-"),
        )
        exe = build_dir / "Lanes Helper.app/Contents/MacOS/LanesHelper"
        self.assertTrue(exe.is_file())

        sock_dir = Path(tempfile.mkdtemp(prefix="mclh-live-", dir="/tmp"))
        sock_path = sock_dir / "h.sock"
        self.addCleanup(lambda: (sock_path.unlink(missing_ok=True), sock_dir.rmdir()))

        env = dict(
            os.environ,
            MCL_HELPER_SOCKET=str(sock_path),
            MCL_HELPER_NO_PROMPT="1",
            MCL_HELPER_TEST_DRY_RUN="1",
        )
        proc = subprocess.Popen(
            [str(exe)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and not sock_path.is_socket():
                time.sleep(0.05)
            self.assertTrue(sock_path.is_socket(), "LanesHelper failed to bind test socket")

            st = helper_client.status(sock_path=sock_path)
            self.assertTrue(st and st.get("ok"))

            # 1. Fast typing: 330+ chars (ASCII + newline + tab + Unicode) must complete in < 1.0s.
            payload = ("The quick brown fox jumps over the lazy dog 1234567890! " * 6) + "\n\tDone."
            self.assertGreaterEqual(len(payload), 330)
            t0 = time.monotonic()
            res = helper_client.type_text(os.getpid(), payload, method="cgevent", sock_path=sock_path)
            elapsed = time.monotonic() - t0
            self.assertTrue(res and res.get("ok"), f"unexpected type response: {res}")
            self.assertEqual(res.get("typed"), len(payload))
            self.assertEqual(res.get("method"), "cgevent_chunked")
            self.assertLess(elapsed, 1.0, f"330-char type took {elapsed:.3f}s (target < 1.0s)")

            # 2. Client disconnect mid-request must not crash or stall the helper.
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as raw:
                raw.connect(str(sock_path))
                req = {"op": "type", "pid": os.getpid(), "text": payload, "method": "cgevent"}
                raw.sendall((json.dumps(req) + "\n").encode("utf-8"))
            # Immediately follow up with another request to confirm helper finished and stayed healthy.
            st2 = helper_client.status(sock_path=sock_path)
            self.assertTrue(st2 and st2.get("ok"))

            # 3. Invalid/missing windowId returns clear error rather than false success.
            bad_click = helper_client.click(os.getpid(), 999999999, 10, 10, sock_path=sock_path)
            self.assertIsNotNone(bad_click)
            self.assertFalse(bad_click.get("ok"))
            self.assertEqual(bad_click.get("error"), "window_not_found")

            bad_type = helper_client.type_text(os.getpid(), "hi", window_id=999999999, sock_path=sock_path)
            self.assertIsNotNone(bad_type)
            self.assertFalse(bad_type.get("ok"))
            self.assertEqual(bad_type.get("error"), "window_not_found")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

    def test_helper_client_lost_input_reply_is_unknown(self):
        """Once click/type/key is sent, a lost or malformed reply must read as 'may have happened'."""
        with tempfile.TemporaryDirectory(dir="/tmp") as temp, socket.socket(socket.AF_UNIX) as server:
            sock = Path(temp) / "helper.sock"
            server.bind(str(sock))
            server.listen()

            def serve():
                for raw in (b"", b'{"ok":', b'{"ok":true}', b"[]\n"):
                    conn, _ = server.accept()
                    with conn:
                        with conn.makefile("rb") as stream:
                            stream.readline()
                        conn.sendall(raw)

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            for op in ("click", "type", "key"):
                self.assertEqual(helper_client._request({"op": op}, sock_path=sock),
                                 {"ok": False, "error": "outcome_unknown", "lostReply": True})
            self.assertIsNone(helper_client.status(sock))
            thread.join(2)
            self.assertFalse(thread.is_alive())
        # Nothing listening: the input never left, so this is a plain failure.
        self.assertIsNone(helper_client.press_key(1, "a", sock_path=sock))

    def test_lane_fallback_reports_unknown_outcome_and_single_key_lists(self):
        sys.path.insert(0, str(ROOT / "tests"))
        from test_runtime_robustness import FakeHelperServer, RpcClient
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        sock = Path(temp.name) / "helper.sock"

        def handler(req):
            if req.get("text") == "lost":
                return {"ok": False, "error": "outcome_unknown", "lostReply": True}
            return {"ok": True, "trusted": True}

        helper = FakeHelperServer(sock, handler)
        self.addCleanup(helper.close)
        backend = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    if 'id' not in req:\n"
            "        continue\n"
            "    if req.get('method') == 'tools/call':\n"
            "        args = req['params'].get('arguments', {})\n"
            "        result = {'isError': True, 'content': [{'type': 'text', 'text': 'refused before dispatch'}],\n"
            "                  '_meta': args.get('_meta', {'mutation_dispatched': False, 'dispatch_state': 'none'})}\n"
            "    elif req.get('method') == 'initialize':\n"
            "        result = {'protocolVersion': '2025-06-18', 'serverInfo': {'name': 'f', 'version': '1'}, 'capabilities': {'tools': {}}}\n"
            "    else:\n"
            "        result = {'tools': []}\n"
            "    print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': result}), flush=True)\n"
        )
        client = RpcClient(
            [sys.executable, "-I", str(SRC / "serialized-mcp.py"), "peekaboo-test", "--peekaboo", "--",
             sys.executable, "-I", "-c", backend],
            dict(os.environ, HOME=str(self.root), MCL_HELPER_SOCKET=str(sock), MCL_LOCK_DIR=str(self.root / "locks"),
                 MCL_MCP_CACHE_DIR=str(self.root / "cache"), AGENT_CHALLENGE_NO_NOTIFY="1"),
        )
        self.addCleanup(client.close)
        calls = iter(range(1, 100))

        def call(tool, **args):
            req_id = next(calls)
            client.send({"jsonrpc": "2.0", "id": req_id, "method": "tools/call",
                         "params": {"name": tool, "arguments": args}})
            reply = client.wait_id(req_id)
            self.assertIsNotNone(reply)
            return reply["result"]

        target = {"app_target": "PID:2147483646", "window_id": 10}
        self.assertFalse(call("press", keys=["return"], **target).get("isError"))
        for extra in ({"keys": ["a", "b"]}, {"keys": ["a"], "key": "b"},
                      {"key": "a", "_meta": {"mutation_dispatched": True, "dispatch_state": "none"}}):
            with self.subTest(extra=extra):
                self.assertTrue(call("press", **target, **extra)["isError"])
        self.assertEqual([req["chord"] for req in helper.requests if req["op"] == "key"], ["return"])
        result = call("type", text="lost", **target)
        self.assertTrue(result["isError"])
        self.assertIn("Do not retry", result["content"][0]["text"])

    def test_install_helper_retries_bootstrap_and_kickstarts_on_rebuild(self):
        hdir = self._make_fake_helper_src()
        ddir = self.root / "data-retry"
        cdir = self.root / "conf-retry"
        ddir.mkdir()
        cdir.mkdir()
        app = ddir / "Lanes Helper.app"
        exe = app / "Contents/MacOS/LanesHelper"
        plist = self.root / "LaunchAgents-retry" / "com.mac-control-lanes.helper.plist"
        sock = cdir / "helper.sock"

        calls = []
        bootstrap_attempts = {"n": 0}

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if len(cmd) >= 2 and str(cmd[1]).endswith("build.sh"):
                exe.parent.mkdir(parents=True, exist_ok=True)
                exe.write_bytes(b"fake-binary")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
            if len(cmd) >= 2 and cmd[0] == "/bin/launchctl":
                if cmd[1] == "print":
                    return subprocess.CompletedProcess(cmd, 113, stdout="", stderr="")
                if cmd[1] == "bootstrap":
                    bootstrap_attempts["n"] += 1
                    # Simulate transient launchd race on first 2 bootstrap calls after bootout.
                    rc = 5 if bootstrap_attempts["n"] < 3 else 0
                    return subprocess.CompletedProcess(cmd, rc, stdout="", stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        res = install_mod.install_helper(
            helper_dir=hdir,
            data_dir=ddir,
            config_dir=cdir,
            helper_app=app,
            helper_plist=plist,
            helper_socket=sock,
            runner=fake_runner,
            status_fn=lambda: {"ok": True, "trusted": 1},
            sleep_fn=lambda _: None,
        )
        self.assertTrue(res["installed"])
        self.assertTrue(res["rebuilt"])
        self.assertTrue(res["trusted"])
        self.assertEqual(bootstrap_attempts["n"], 3)
        self.assertTrue(any(c[:3] == ["/bin/launchctl", "kickstart", "-k"] for c in calls))

    def test_doctor_helper_uses_live_status_and_warns_when_unloaded_or_untrusted(self):
        app = self.root / "Lanes Helper.app"
        exe = app / "Contents/MacOS/LanesHelper"
        exe.parent.mkdir(parents=True)
        exe.write_bytes(b"fake-binary")
        sock = self.root / "helper.sock"
        plist = self.root / "com.mac-control-lanes.helper.plist"

        def run_check(status_val, loaded):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                doctor_mod.check_helper(
                    helper_app=app,
                    helper_socket=sock,
                    helper_plist=plist,
                    status_fn=lambda: status_val,
                    agent_loaded_fn=lambda: loaded,
                )
            return buf.getvalue()

        # 1. Agent unloaded and socket refuses connections -> WARN for both.
        out1 = run_check(None, False)
        self.assertIn("WARN Lanes Helper LaunchAgent not loaded", out1)
        self.assertIn("WARN Lanes Helper installed", out1)
        self.assertNotIn("OK   Lanes Helper", out1)

        # 2. Agent loaded, socket returns trusted=0 (int false from ObjC) -> WARN, NOT OK!
        out2 = run_check({"ok": True, "trusted": 0}, True)
        self.assertIn("WARN Lanes Helper running (Accessibility not granted", out2)
        self.assertNotIn("OK   Lanes Helper", out2)

        # 3. Agent loaded, socket returns trusted=1 -> OK!
        out3 = run_check({"ok": True, "trusted": 1}, True)
        self.assertIn("OK   Lanes Helper running (Accessibility granted", out3)
        self.assertNotIn("WARN", out3)


if __name__ == "__main__":
    unittest.main()
