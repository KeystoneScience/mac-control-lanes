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
sys.path.insert(0, str(ROOT / "tests"))
from test_runtime_robustness import FakeHelperServer, RpcClient  # noqa: E402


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
            for _ in range(7):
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
        self.assertTrue(helper_client.click(1234, 56, 100, 200, sock_path=sock_path, no_activate=True)["ok"])
        self.assertTrue(helper_client.type_text(1234, "hello", sock_path=sock_path, no_activate=True)["ok"])
        self.assertTrue(helper_client.press_key(1234, "a", sock_path=sock_path, no_activate=True)["ok"])
        t.join(timeout=3)
        self.assertEqual([r["op"] for r in received], ["status", "enable-ax", "click", "type", "click", "type", "key"])
        self.assertTrue(all("noActivate" not in req for req in received[:4]))
        self.assertTrue(all(req["noActivate"] is True for req in received[4:]))

    def _build_helper(self):
        if sys.platform != "darwin" or not (shutil.which("clang") or shutil.which("swiftc")):
            self.skipTest("macOS compiler required")
        cls = type(self)
        if hasattr(cls, "_helper_exe"):
            return cls._helper_exe
        temp = tempfile.TemporaryDirectory(prefix="mclh-build-")
        cls.addClassCleanup(temp.cleanup)
        build_dir = Path(temp.name)
        subprocess.run(
            ["/bin/sh", str(ROOT / "helper/build.sh"), str(build_dir)],
            check=True,
            capture_output=True,
            text=True,
            env=dict(os.environ, MCL_HELPER_SIGN_IDENTITY="-"),
        )
        exe = build_dir / "Lanes Helper.app/Contents/MacOS/LanesHelper"
        self.assertTrue(exe.is_file())
        cls._helper_exe = exe
        return exe

    def _native_helpers(self):
        swift = self._build_helper()
        objc = swift.parents[3] / "LanesHelper-objc"
        if not objc.exists():
            subprocess.run(["clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-framework", "AppKit",
                            "-framework", "ApplicationServices", "-framework", "CoreGraphics", "-framework", "Carbon",
                            str(ROOT / "helper/LanesHelper.m"), "-o", str(objc)], check=True)
        return swift, objc

    @contextlib.contextmanager
    def _dry_run_helper(self, exe, **flags):
        sock_dir = Path(tempfile.mkdtemp(prefix="mclh-live-", dir="/tmp"))
        sock_path = sock_dir / "h.sock"
        self.addCleanup(lambda: (sock_path.unlink(missing_ok=True), sock_dir.rmdir()))

        env = dict(
            os.environ,
            MCL_HELPER_SOCKET=str(sock_path),
            MCL_HELPER_NO_PROMPT="1",
            MCL_HELPER_TEST_DRY_RUN="1",
            MCL_HELPER_TEST_FORCE_LOCKED="0",
            MCL_HELPER_TEST_FORCE_SESSION_UNKNOWN="0",
        )
        env.update(flags)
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
            yield sock_path
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

    def test_compiled_helper_fast_type_disconnect_and_window_errors(self):
        with self._dry_run_helper(self._build_helper()) as sock_path:
            st = helper_client.status(sock_path=sock_path)
            self.assertTrue(st and st.get("ok"))
            self.assertEqual(st.get("sessionState"), "active")
            self.assertNotIn("sessionReason", st)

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

    def test_compiled_helper_times_out_stalled_client(self):
        with self._dry_run_helper(self._build_helper()) as sock_path:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stalled:
                stalled.settimeout(6)
                stalled.connect(str(sock_path))
                start = time.monotonic()
                stalled.sendall(b'{"op":')
                self.assertEqual(stalled.recv(1), b"")
                self.assertGreater(time.monotonic() - start, 1.5)
                self.assertTrue(helper_client.status(sock_path=sock_path)["ok"])

    def test_compiled_helper_refuses_locked_and_unknown_sessions(self):
        for exe in self._native_helpers():
            for flag, state, error, reason in (
                ("MCL_HELPER_TEST_FORCE_LOCKED", "locked", "screen_locked", "macOS session is locked (forced test)"),
                ("MCL_HELPER_TEST_FORCE_SESSION_UNKNOWN", "unknown", "session_state_unknown", "macOS session state unknown (forced test)"),
            ):
                with self.subTest(state=state), self._dry_run_helper(exe, **{flag: "1"}) as sock_path:
                    status = helper_client.status(sock_path=sock_path)
                    self.assertTrue(status and status.get("ok"))
                    self.assertEqual(status.get("sessionState"), state)
                    self.assertEqual(status.get("sessionReason"), reason)
                    for res in (
                        helper_client.click(os.getpid(), 1, 10, 10, sock_path=sock_path),
                        helper_client.type_text(os.getpid(), "hello", sock_path=sock_path),
                        helper_client.press_key(os.getpid(), "return", sock_path=sock_path),
                    ):
                        self.assertEqual(res, {"ok": False, "error": error, "sessionState": state, "reason": reason})

    def test_no_activate_and_validation_in_both_helpers(self):
        for exe in self._native_helpers():
            with self.subTest(exe=exe.name), self._dry_run_helper(exe) as sock:
                self.assertIs(helper_client.status(sock)["supportsNoActivate"], True)
                for req in [{"op": "click", "x": 1, "y": 1, "windowId": 999999999},
                            {"op": "type", "text": "sample"}, {"op": "key", "chord": "a"}]:
                    req.update(pid=os.getpid(), noActivate=True)
                    result = helper_client._request(req, sock_path=sock)
                    if req["op"] == "click":
                        self.assertEqual(result["error"], "window_not_found")
                    else:
                        self.assertTrue(result["ok"] and result["dryRun"] and result["frontmostUnchanged"])
                        self.assertIs(result["activated"], False)
                    for bad in ({"windowId": -1}, {"windowId": 2**32}, {"noActivate": "false"}):
                        self.assertEqual(helper_client._request(req | bad, sock_path=sock)["error"], "invalid_argument")

    def test_helper_client_truncated_mutation_reply_is_unknown(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as temp, socket.socket(socket.AF_UNIX) as server:
            sock = Path(temp) / "helper.sock"
            server.bind(str(sock))
            server.listen()
            def serve():
                for raw in (b"", b'{"ok":', b'{"ok":true}', b'[]\n'):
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
        self.assertIsNone(helper_client.press_key(1, "a", sock_path=sock))

    def _background_lane(self, helper_handler, mode_flag="--peekaboo-background"):
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        sock = Path(temp.name) / "helper.sock"
        helper = FakeHelperServer(sock, helper_handler)
        self.addCleanup(helper.close)
        started = self.root / "started"
        dispatched = self.root / "dispatched"
        code = '''
import json, sys
from pathlib import Path
Path(sys.argv[1]).touch()
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    if req.get("method") == "tools/call":
        Path(sys.argv[2]).touch()
        args = req["params"].get("arguments", {})
        result = {"isError": True, "content": [{"type": "text", "text": args.get("_error", "Unsupported input")}],
                  "_meta": args.get("_meta", {"mutation_dispatched": False, "dispatch_state": "none", "effect": "refused"})}
    elif req.get("method") == "initialize":
        result = {"protocolVersion": "2025-06-18", "serverInfo": {"name": "fixture", "version": "1"}, "capabilities": {"tools": {}}}
    else:
        result = {"tools": []}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": result}), flush=True)
'''
        client = RpcClient([sys.executable, "-I", str(SRC / "serialized-mcp.py"), "peekaboo-test", mode_flag, "--",
                            sys.executable, "-I", "-c", code, str(started), str(dispatched)],
                           dict(os.environ, HOME=str(self.root), MCL_HELPER_SOCKET=str(sock),
                                MCL_LOCK_DIR=str(self.root / "locks"), MCL_MCP_CACHE_DIR=str(self.root / "cache"), AGENT_CHALLENGE_NO_NOTIFY="1"))
        self.addCleanup(client.close)
        def call(_tool_name, **args):
            client.send({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": _tool_name, "arguments": args}})
            reply = client.wait_id(1)
            self.assertIsNotNone(reply)
            return reply["result"]
        return call, helper, started, dispatched

    def test_strict_background_veto_before_backend_or_helper(self):
        call, helper, started, dispatched = self._background_lane(lambda req: {"ok": True, "sessionState": "active"})
        for name, args in (("click", {"foreground": True}), ("click", {"background": False}),
                           ("see", {"capture_focus": "foreground"}), ("app", {"action": "switch"}), ("window", {"action": "focus"})):
            with self.subTest(name=name, args=args):
                result = call(name, **args)
                self.assertTrue(result["isError"])
                self.assertIn("background PID/window-scoped", result["content"][0]["text"])
        self.assertEqual(helper.requests, [])
        self.assertFalse(started.exists() or dispatched.exists())

    def test_default_unified_mode_blocks_unnecessary_foreground_but_allows_interactive(self):
        call, helper, started, dispatched = self._background_lane(
            lambda req: {"ok": True, "sessionState": "active"},
            mode_flag="--peekaboo",
        )
        for name, args in (("app", {"action": "launch", "name": "Notes", "foreground": True}),
                           ("see", {"capture_focus": "foreground"}),
                           ("inspect_ui", {"foreground": True}),
                           ("window", {"action": "list", "foreground": True})):
            with self.subTest(name=name, args=args):
                result = call(name, **args)
                self.assertTrue(result["isError"])
                self.assertIn("Foreground is not needed", result["content"][0]["text"])
        self.assertFalse(started.exists() or dispatched.exists())
        # Interactive foreground fallback IS allowed when necessary:
        res = call("type", app="Notes", foreground=True, text="hi")
        self.assertTrue(started.exists() and dispatched.exists())
        self.assertNotIn("Foreground is not needed", res["content"][0]["text"])

    def test_session_veto_before_start_and_again_before_dispatch(self):
        state = "locked"
        def status(req):
            return {"ok": True, "sessionState": "locked" if started.exists() else state}
        call, helper, started, dispatched = self._background_lane(status)
        for state, error in (("locked", "screen_locked"), ("unknown", "session_state_unknown")):
            self.assertIn(error, call("inspect_ui")["content"][0]["text"])
            self.assertFalse(started.exists() or dispatched.exists())
        state = "active"
        self.assertIn("screen_locked", call("inspect_ui")["content"][0]["text"])
        self.assertTrue(started.exists())
        self.assertFalse(dispatched.exists())
        self.assertTrue(all(req["op"] == "status" for req in helper.requests))
        checks = len(helper.requests)
        call("permissions")
        self.assertTrue(dispatched.exists())
        self.assertEqual(len(helper.requests), checks)

    def test_strict_fallback_proof_and_no_activate(self):
        def handler(req):
            if req.get("text") == "lost":
                return {"ok": False, "error": "outcome_unknown", "lostReply": True}
            return {"ok": True, "sessionState": "active", "supportsNoActivate": True}
        call, helper, _, _ = self._background_lane(handler)
        target = {"pid": 2147483646, "window_id": 10}
        for name, args in (("click", {"coords": "10,20"}), ("type", {"text": "hello", "clear": True}), ("press", {"keys": ["return"]})):
            self.assertFalse(call(name, **target, **args).get("isError"))
        mutations = [req for req in helper.requests if req["op"] not in ("status", "enable-ax")]
        self.assertEqual([req["op"] for req in mutations], ["click", "key", "type", "key"])
        self.assertTrue(all(req["noActivate"] is True for req in mutations))
        for extra in ({"keys": ["a", "b"]}, {"keys": ["a"], "key": "b"},
                      {"key": "a", "_meta": {"mutation_dispatched": True, "dispatch_state": "none"}},
                      {"key": "a", "_error": "Permission denied"}):
            self.assertTrue(call("press", **target, **extra)["isError"])
        self.assertEqual([req for req in helper.requests if req["op"] == "key"], [req for req in mutations if req["op"] == "key"])
        result = call("type", **target, text="lost")
        self.assertTrue(result["isError"])
        self.assertIn("Do not retry", result["content"][0]["text"])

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
