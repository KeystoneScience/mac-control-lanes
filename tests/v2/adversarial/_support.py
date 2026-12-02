import json
import os
import select
import subprocess
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
DEV = ROOT / "out/dev"
CONTRACTS = ROOT / "Sources/MCLContracts/Contracts.swift"
FRAME_LIMIT = 4 * 1024 * 1024
MCP_VERSION = "2025-11-25"


def unavailable(test, reason):
    if os.environ.get("MCL_REQUIRE_ARTIFACTS") == "1":
        test.fail(reason)
    test.skipTest(reason)


def lanesctl(test):
    override = os.environ.get("MCL_LANESCTL_BIN")
    candidate = Path(override).expanduser() if override else DEV / "bin/lanesctl"
    if not candidate.is_file() or not os.access(candidate, os.X_OK):
        reason = f"No executable lanesctl at {candidate}; build out/dev or set MCL_LANESCTL_BIN"
        if override:
            test.fail(reason)
        unavailable(test, reason)
    return candidate.absolute()


def private_root(test):
    directory = tempfile.TemporaryDirectory(prefix="mcl-adversarial-", dir="/tmp")
    test.addCleanup(directory.cleanup)
    return Path(directory.name)


def isolated_env(root):
    paths = {name: root / name for name in ("home", "tmp", "config", "data", "state", "cache")}
    for directory in paths.values():
        directory.mkdir(mode=0o700, exist_ok=True)
    return {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(paths["home"]),
        "CFFIXED_USER_HOME": str(paths["home"]),
        "TMPDIR": str(paths["tmp"]),
        "XDG_CONFIG_HOME": str(paths["config"]),
        "XDG_DATA_HOME": str(paths["data"]),
        "XDG_STATE_HOME": str(paths["state"]),
        "XDG_CACHE_HOME": str(paths["cache"]),
        "MCL_CONFIG_DIR": str(paths["config"]),
        "MCL_DATA_DIR": str(paths["data"]),
        "MCL_STATE_DIR": str(paths["state"]),
    }


def rpc(request_id, method, params=None):
    request = {"jsonrpc": "2.0", "method": method}
    if request_id is not None:
        request["id"] = request_id
    if params is not None:
        request["params"] = params
    return request


def frame(request):
    return json.dumps(request, separators=(",", ":"), allow_nan=False).encode() + b"\n"


def fixture_mcp(test, binary, root, fixture):
    env = isolated_env(root)
    (Path(env["MCL_CONFIG_DIR"]) / "config.toml").write_text(
        "[desktop]\nallow_foreground = false\n", encoding="utf-8"
    )
    fixture_path = root / "synthetic fixture.json"
    fixture_path.write_text(json.dumps(fixture), encoding="utf-8")
    stderr = (root / "stderr.txt").open("w+b")
    test.addCleanup(stderr.close)
    process = subprocess.Popen(
        [str(binary), "mcp", "--lane", "desktop", "--engine", "native", "--surface", "compact",
         "--fixture", str(fixture_path)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
        bufsize=0, cwd=root, env=env,
    )
    test.addCleanup(process.stdout.close)
    test.addCleanup(process.stdin.close)
    test.addCleanup(stop, process)
    return Stdio(test, process, stderr)


def stop(process):
    if process.poll() is None:
        process.kill()
    process.wait(timeout=5)


class Stdio:
    def __init__(self, test, process, stderr):
        self.test = test
        self.process = process
        self.stderr = stderr
        self.pending = bytearray()
        os.set_blocking(process.stdin.fileno(), False)

    def diagnostic(self):
        return f"exit={self.process.poll()}, stderr={os.pread(self.stderr.fileno(), 2048, 0)!r}"

    def send(self, payload):
        deadline = time.monotonic() + 8
        fd = self.process.stdin.fileno()
        remainder = memoryview(payload)
        while remainder:
            _, ready, _ = select.select([], [fd], [], max(0, deadline - time.monotonic()))
            self.test.assertTrue(ready, f"MCP write timed out: {self.diagnostic()}")
            try:
                remainder = remainder[os.write(fd, remainder):]
            except BlockingIOError:
                continue
            except BrokenPipeError:
                self.test.fail(f"MCP closed stdin early: {self.diagnostic()}")

    def receive(self, *, allow_eof=False):
        deadline = time.monotonic() + 8
        fd = self.process.stdout.fileno()
        while b"\n" not in self.pending:
            ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
            self.test.assertTrue(ready, f"MCP response timed out: {self.diagnostic()}")
            chunk = os.read(fd, 65536)
            if not chunk:
                if allow_eof and not self.pending:
                    return None
                self.test.fail(f"MCP stdout closed without a complete frame: {self.diagnostic()}")
            self.pending.extend(chunk)
            self.test.assertLessEqual(len(self.pending), FRAME_LIMIT + 1, "Unbounded MCP output")
        line, _, self.pending = self.pending.partition(b"\n")
        try:
            message = json.loads(line)
        except (ValueError, UnicodeError):
            self.test.fail(f"Non-JSON MCP stdout: {bytes(line[:160])!r}")
        self.test.assertIsInstance(message, dict)
        self.test.assertEqual(message.get("jsonrpc"), "2.0")
        self.test.assertIn("id", message)
        self.test.assertNotEqual("result" in message, "error" in message)
        return message

    def ask(self, request_id, method, params=None):
        self.send(frame(rpc(request_id, method, params)))
        response = self.receive()
        self.test.assertEqual(response["id"], request_id)
        return response

    def initialize(self):
        response = self.ask(1, "initialize", {
            "protocolVersion": MCP_VERSION, "capabilities": {},
            "clientInfo": {"name": "synthetic-adversarial", "version": "1"},
        })
        self.test.assertEqual(response.get("result", {}).get("protocolVersion"), MCP_VERSION, response)
        self.send(frame(rpc(None, "notifications/initialized")))
