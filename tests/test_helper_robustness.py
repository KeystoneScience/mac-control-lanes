import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import helper_client  # noqa: E402


def _raw_request(sock_path: Path, payload: dict, timeout: float = 3.0):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(str(sock_path))
        conn.sendall((json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8"))
        chunks = []
        while True:
            data = conn.recv(4096)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    raw = b"".join(chunks).split(b"\n", 1)[0]
    return json.loads(raw.decode("utf-8")) if raw else None


class HelperRobustnessTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if sys.platform != "darwin" or not (shutil.which("clang") or shutil.which("swiftc")):
            raise unittest.SkipTest("macOS compiler required")
        cls._build_tmp = tempfile.TemporaryDirectory(prefix="mclh-rob-build-")
        cls.build_dir = Path(cls._build_tmp.name).resolve()
        env = dict(os.environ, MCL_HELPER_SIGN_IDENTITY="-")
        subprocess.run(
            ["/bin/sh", str(ROOT / "helper/build.sh"), str(cls.build_dir)],
            check=True,
            capture_output=True,
            text=True,
            env=env,
        )
        cls.exe = cls.build_dir / "Lanes Helper.app/Contents/MacOS/LanesHelper"
        if not cls.exe.is_file():
            raise RuntimeError(f"built helper executable missing at {cls.exe}")

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "_build_tmp"):
            cls._build_tmp.cleanup()

    def _make_sock_dir(self, prefix="mclh-rob-"):
        d = Path(tempfile.mkdtemp(prefix=prefix, dir="/tmp"))
        self.addCleanup(lambda: shutil.rmtree(d, ignore_errors=True))
        return d

    def _start_helper(self, sock_path: Path, dry_run: bool = True):
        env = dict(
            os.environ,
            MCL_HELPER_SOCKET=str(sock_path),
            MCL_HELPER_NO_PROMPT="1",
            MCL_HELPER_TEST_DRY_RUN="1" if dry_run else "0",
        )
        proc = subprocess.Popen(
            [str(self.exe)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.addCleanup(lambda: self._stop_proc(proc))
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                break
            if sock_path.is_socket():
                st = helper_client.status(sock_path=sock_path)
                if st and st.get("ok"):
                    return proc
            time.sleep(0.05)
        self.fail(f"LanesHelper failed to start on {sock_path} (rc={proc.poll()})")

    @staticmethod
    def _stop_proc(proc: subprocess.Popen):
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        for stream in (proc.stdout, proc.stderr):
            if stream:
                try:
                    stream.close()
                except OSError:
                    pass

    def test_invalid_ids_rejected_without_crash_or_truncation(self):
        sock_dir = self._make_sock_dir()
        sock_path = sock_dir / "h.sock"
        self._start_helper(sock_path, dry_run=True)

        my_pid = os.getpid()
        bad_pids = [
            0,
            -1,
            2**31,             # INT32_MAX + 1
            2**32 + my_pid,    # would truncate to my_pid in 32-bit
            2**64,             # > uint64
            1.5,
            True,
            False,
            "123",
            None,
        ]
        for bad_pid in bad_pids:
            for req in (
                {"op": "enable-ax", "pid": bad_pid},
                {"op": "click", "pid": bad_pid, "windowId": 1, "x": 10, "y": 10},
                {"op": "type", "pid": bad_pid, "text": "hello"},
                {"op": "key", "pid": bad_pid, "chord": "a"},
            ):
                res = _raw_request(sock_path, req)
                self.assertIsNotNone(res, f"no response for {req}")
                self.assertFalse(res.get("ok"), f"expected failure for {req}: {res}")
                self.assertEqual(res.get("error"), "invalid_argument", f"bad error for {req}: {res}")

        bad_wids = [
            0,
            -5,
            2**32,             # UINT32_MAX + 1
            2**32 + 42,        # would truncate to 42 in 32-bit
            2**64,
            1.5,
            True,
            "42",
        ]
        for bad_wid in bad_wids:
            for req in (
                {"op": "click", "pid": my_pid, "windowId": bad_wid, "x": 10, "y": 10},
                {"op": "type", "pid": my_pid, "windowId": bad_wid, "text": "hello"},
                {"op": "key", "pid": my_pid, "windowId": bad_wid, "chord": "a"},
            ):
                res = _raw_request(sock_path, req)
                self.assertIsNotNone(res, f"no response for {req}")
                self.assertFalse(res.get("ok"), f"expected failure for {req}: {res}")
                self.assertEqual(res.get("error"), "invalid_argument", f"bad error for {req}: {res}")

        # Non-numeric / boolean click coordinates and count are also rejected.
        for req in (
            {"op": "click", "pid": my_pid, "windowId": 1, "x": True, "y": 10},
            {"op": "click", "pid": my_pid, "windowId": 1, "x": 10, "y": "20"},
            {"op": "click", "pid": my_pid, "windowId": 1, "x": 10, "y": 20, "count": 1.5},
        ):
            res = _raw_request(sock_path, req)
            self.assertEqual(res.get("error"), "invalid_argument", f"bad error for {req}: {res}")

        # Helper must still be alive and responsive after all invalid requests.
        st = helper_client.status(sock_path=sock_path)
        self.assertTrue(st and st.get("ok"))

    def test_dry_run_suppresses_mutations_while_keeping_validation(self):
        sock_dir = self._make_sock_dir()
        sock_path = sock_dir / "h.sock"
        self._start_helper(sock_path, dry_run=True)

        my_pid = os.getpid()
        dead_pid = 2147483646

        # enable-ax: suppresses AX writes, does not cache, still validates live process.
        en = _raw_request(sock_path, {"op": "enable-ax", "pid": my_pid})
        self.assertTrue(en.get("ok"), f"unexpected enable-ax: {en}")
        self.assertTrue(en.get("dryRun"))
        self.assertFalse(en.get("cached"))
        self.assertFalse(en.get("manual"))
        self.assertFalse(en.get("enhanced"))
        st = helper_client.status(sock_path=sock_path)
        self.assertNotIn(my_pid, st.get("cachedPids", []))

        en_dead = _raw_request(sock_path, {"op": "enable-ax", "pid": dead_pid})
        self.assertFalse(en_dead.get("ok"))
        self.assertEqual(en_dead.get("error"), "process_not_running")

        # type: default method (not method=cgevent) must still suppress AX writes and keystrokes.
        ty = _raw_request(sock_path, {"op": "type", "pid": my_pid, "text": "dry run test"})
        self.assertTrue(ty.get("ok"), f"unexpected type: {ty}")
        self.assertTrue(ty.get("dryRun"))
        self.assertEqual(ty.get("method"), "cgevent_chunked")
        self.assertEqual(ty.get("typed"), len("dry run test"))

        ty_bad_win = _raw_request(sock_path, {"op": "type", "pid": my_pid, "windowId": 999999999, "text": "hi"})
        self.assertFalse(ty_bad_win.get("ok"))
        self.assertEqual(ty_bad_win.get("error"), "window_not_found")

        # key: modifier chord suppressed in dry run, invalid modifier/window still validated.
        ky = _raw_request(sock_path, {"op": "key", "pid": my_pid, "chord": "cmd+shift+a"})
        self.assertTrue(ky.get("ok"), f"unexpected key: {ky}")
        self.assertTrue(ky.get("dryRun"))
        self.assertEqual(ky.get("chord"), "cmd+shift+a")

        ky_bad_mod = _raw_request(sock_path, {"op": "key", "pid": my_pid, "chord": "bogus+a"})
        self.assertFalse(ky_bad_mod.get("ok"))
        self.assertIn("unknown modifier", ky_bad_mod.get("error", ""))

        ky_bad_win = _raw_request(sock_path, {"op": "key", "pid": my_pid, "windowId": 999999999, "chord": "a"})
        self.assertFalse(ky_bad_win.get("ok"))
        self.assertEqual(ky_bad_win.get("error"), "window_not_found")

        # click: validation still runs for missing window and dead pid.
        ck_bad_win = _raw_request(sock_path, {"op": "click", "pid": my_pid, "windowId": 999999999, "x": 5, "y": 5})
        self.assertFalse(ck_bad_win.get("ok"))
        self.assertEqual(ck_bad_win.get("error"), "window_not_found")

        ck_dead = _raw_request(sock_path, {"op": "click", "pid": dead_pid, "windowId": 1, "x": 5, "y": 5})
        self.assertFalse(ck_dead.get("ok"))
        self.assertEqual(ck_dead.get("error"), "process_not_running")

    def test_socket_startup_refuses_regular_file_and_live_socket_and_preserves_parent_mode(self):
        # 1. Existing regular file at socket path: must refuse (exit non-zero), preserve file and parent perms.
        reg_dir = self._make_sock_dir("mclh-reg-")
        os.chmod(reg_dir, 0o755)
        reg_file = reg_dir / "not-a-socket"
        reg_file.write_text("keep-me", encoding="utf-8")

        env_reg = dict(
            os.environ,
            MCL_HELPER_SOCKET=str(reg_file),
            MCL_HELPER_NO_PROMPT="1",
            MCL_HELPER_TEST_DRY_RUN="1",
        )
        res_reg = subprocess.run([str(self.exe)], env=env_reg, capture_output=True, text=True, timeout=5)
        self.assertNotEqual(res_reg.returncode, 0, "helper must exit non-zero when socket path is a regular file")
        self.assertTrue(reg_file.is_file())
        self.assertEqual(reg_file.read_text(encoding="utf-8"), "keep-me")
        self.assertEqual(stat.S_IMODE(reg_dir.stat().st_mode), 0o755, "existing parent dir permissions must not be changed")

        # 2. Live socket at socket path: second helper must exit 0 without unlinking first helper's socket.
        live_dir = self._make_sock_dir("mclh-dup-")
        os.chmod(live_dir, 0o755)
        live_sock = live_dir / "h.sock"
        proc1 = self._start_helper(live_sock, dry_run=True)
        st1 = helper_client.status(sock_path=live_sock)
        self.assertTrue(st1 and st1.get("ok"))
        self.assertEqual(st1.get("pid"), proc1.pid)
        self.assertEqual(stat.S_IMODE(live_dir.stat().st_mode), 0o755, "existing parent dir permissions must not be changed")

        env_dup = dict(
            os.environ,
            MCL_HELPER_SOCKET=str(live_sock),
            MCL_HELPER_NO_PROMPT="1",
            MCL_HELPER_TEST_DRY_RUN="1",
        )
        res_dup = subprocess.run([str(self.exe)], env=env_dup, capture_output=True, text=True, timeout=5)
        self.assertEqual(res_dup.returncode, 0, f"second helper should exit 0 when live socket exists; stderr={res_dup.stderr!r}")

        st1_after = helper_client.status(sock_path=live_sock)
        self.assertTrue(st1_after and st1_after.get("ok"))
        self.assertEqual(st1_after.get("pid"), proc1.pid, "first helper must remain reachable on the socket")

        # 3. Stale socket (refuses connections): helper unlinks it and starts cleanly.
        stale_dir = self._make_sock_dir("mclh-stale-")
        stale_sock = stale_dir / "h.sock"
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(stale_sock))
        srv.close()  # leaves stale socket file behind
        self.assertTrue(stale_sock.is_socket())
        proc_stale = self._start_helper(stale_sock, dry_run=True)
        st_stale = helper_client.status(sock_path=stale_sock)
        self.assertTrue(st_stale and st_stale.get("ok") and st_stale.get("pid") == proc_stale.pid)

        # 4. Non-existent parent directory is created with mode 0700.
        new_base = self._make_sock_dir("mclh-newdir-")
        new_parent = new_base / "private"
        new_sock = new_parent / "h.sock"
        self.assertFalse(new_parent.exists())
        self._start_helper(new_sock, dry_run=True)
        self.assertTrue(new_parent.is_dir())
        self.assertEqual(stat.S_IMODE(new_parent.stat().st_mode), 0o700)

    def test_slow_client_read_deadline_and_concurrent_health(self):
        sock_dir = self._make_sock_dir("mclh-slow-")
        sock_path = sock_dir / "h.sock"
        self._start_helper(sock_path, dry_run=True)

        slow = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(slow.close)
        t0 = time.monotonic()
        slow.connect(str(sock_path))
        # Send an incomplete JSON line without a trailing newline and stall.
        slow.sendall(b'{"op":"stat')

        # Another client must NOT be blocked by the stalled slow client.
        t_req = time.monotonic()
        st = helper_client.status(sock_path=sock_path)
        req_elapsed = time.monotonic() - t_req
        self.assertTrue(st and st.get("ok"))
        self.assertLess(req_elapsed, 0.75, f"healthy client blocked by slow client ({req_elapsed:.3f}s)")

        # The slow client itself must be closed by the ~2s read deadline.
        slow.settimeout(4.0)
        data = slow.recv(4096)
        closed_after = time.monotonic() - t0
        self.assertEqual(data, b"", f"expected EOF on slow client timeout, got {data!r}")
        self.assertGreaterEqual(closed_after, 1.5, f"slow client closed too early ({closed_after:.3f}s)")
        self.assertLess(closed_after, 3.8, f"slow client not closed near 2s deadline ({closed_after:.3f}s)")

        # Helper remains healthy afterwards.
        st2 = helper_client.status(sock_path=sock_path)
        self.assertTrue(st2 and st2.get("ok"))


if __name__ == "__main__":
    unittest.main()
