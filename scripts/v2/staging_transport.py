"""Bounded private pipe transport shared by the staging CDP and MCP clients."""

import contextlib
import json
import os
import select
import signal
import subprocess
import time


class Failure(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


@contextlib.contextmanager
def child(argv, env, cwd):
    process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               env=env, cwd=cwd, start_new_session=True)
    try:
        yield process
    finally:
        process.stdin.close()
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if process.poll() is not None:
                break
            try:
                os.killpg(process.pid, sig)
            except ProcessLookupError:
                break
            try:
                process.wait(timeout=2)
                break
            except subprocess.TimeoutExpired:
                continue
        process.wait(timeout=3)
        process.stdout.close()


class Client:
    def __init__(self, process, mcp=False):
        self.process = process
        self.mcp = mcp
        self.separator = b"\n" if mcp else b"\0"
        self.buffer = bytearray()
        self.sequence = 0

    def send(self, message):
        if self.mcp:
            message = {**message, "jsonrpc": "2.0"}
        frame = json.dumps(message, separators=(",", ":")).encode() + self.separator
        fd = self.process.stdin.fileno()
        require(len(frame) < 4096 and select.select([], [fd], [], 5)[1], "Staging request unavailable")
        require(os.write(fd, frame) == len(frame), "Incomplete staging request; not retried")

    def request(self, method, params=None, **scope):
        self.sequence += 1
        self.send({"id": self.sequence, "method": method, "params": params or {}, **scope})
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            end = self.buffer.find(self.separator)
            if end < 0:
                fd = self.process.stdout.fileno()
                require(len(self.buffer) <= 4 * 1024 * 1024, "Staging response too large")
                require(select.select([fd], [], [], max(0, deadline - time.monotonic()))[0], method + " timed out")
                chunk = os.read(fd, 65536)
                require(chunk, method + ": private staging process closed its pipe")
                self.buffer.extend(chunk)
                continue
            reply = json.loads(bytes(self.buffer[:end]))
            del self.buffer[:end + 1]
            if "method" in reply and "id" not in reply:
                continue
            require(reply.get("id") == self.sequence and "result" in reply and "error" not in reply, method + " failed")
            return reply["result"]
        raise Failure(method + " timed out")
