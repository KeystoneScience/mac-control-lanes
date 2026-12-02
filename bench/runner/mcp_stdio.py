import json
import os
import select
import subprocess
import time

from catalog import normalize_catalog
from tokenizer import canonical_json, fingerprint, measure


MAX_FRAME = 16 * 1024 * 1024
MAX_CATALOG_PAGES = 100
PROTOCOL_VERSIONS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}


class FixtureMCP:
    def __init__(self, executable, lane, fixture, timeout):
        if not fixture or fixture.startswith("-"):
            raise ValueError("A fixture selector is required; the benchmark never launches a real lane")
        self.command = [executable, "mcp", "--lane", lane, "--surface", "compact", "--fixture", fixture]
        self.timeout = timeout
        self.process = None
        self.buffer = bytearray()
        self.request_id = 0
        self.instructions = ""
        self.catalog_diagnostics = {}
        self.last_response = ""

    def __enter__(self):
        self.process = subprocess.Popen(self.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            os.set_blocking(self.process.stdin.fileno(), False)
            result = self.request("initialize", {
                "protocolVersion": "2025-11-25",
                "capabilities": {},
                "clientInfo": {"name": "lanes-token-benchmark", "version": "1"},
            })
            if not isinstance(result, dict) or result.get("protocolVersion") not in PROTOCOL_VERSIONS:
                raise ValueError("Fixture server did not negotiate a supported MCP version")
            self.instructions = result.get("instructions", "")
            if not isinstance(self.instructions, str):
                raise ValueError("Invalid MCP initialization instructions")
            self.send({"jsonrpc": "2.0", "method": "notifications/initialized"}, time.monotonic() + self.timeout)
        except BaseException:
            self.close()
            raise
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        if self.process is None:
            return
        self.process.stdin.close()
        try:
            self.process.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        finally:
            self.process.stdout.close()

    def send(self, message, deadline):
        payload = (canonical_json(message) + "\n").encode("utf-8")
        if len(payload) > MAX_FRAME:
            raise ValueError("Fixture MCP request exceeded frame limit")
        pipe = self.process.stdin.fileno()
        pending = memoryview(payload)
        while pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([], [pipe], [], remaining)[1]:
                raise TimeoutError("Timed out writing to fixture MCP")
            try:
                pending = pending[os.write(pipe, pending):]
            except BlockingIOError:
                continue

    def receive(self, deadline):
        pipe = self.process.stdout.fileno()
        while True:
            boundary = self.buffer.find(b"\n")
            if boundary >= 0:
                if boundary > MAX_FRAME:
                    raise ValueError("Fixture MCP response exceeded frame limit")
                line = bytes(self.buffer[:boundary])
                del self.buffer[:boundary + 1]
                try:
                    self.last_response = line.decode("utf-8") + "\n"
                    message = json.loads(self.last_response)
                except (ValueError, UnicodeDecodeError) as exc:
                    raise ValueError("Invalid fixture MCP response JSON") from exc
                if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
                    raise ValueError("Invalid fixture MCP response envelope")
                return message
            if len(self.buffer) > MAX_FRAME:
                raise ValueError("Fixture MCP response exceeded frame limit")
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([pipe], [], [], remaining)[0]:
                raise TimeoutError("Timed out reading from fixture MCP")
            data = os.read(pipe, 65536)
            if not data:
                raise ValueError("Fixture MCP process exited before responding")
            self.buffer.extend(data)

    def request(self, method, params):
        self.request_id += 1
        deadline = time.monotonic() + self.timeout
        self.send({"jsonrpc": "2.0", "id": self.request_id, "method": method, "params": params}, deadline)
        while time.monotonic() < deadline:
            message = self.receive(deadline)
            if "method" in message and "id" not in message:
                continue
            if type(message.get("id")) is not int or message["id"] != self.request_id:
                raise ValueError(f"Unexpected fixture MCP message during {method}")
            if "error" in message:
                error = message["error"]
                code = error.get("code") if isinstance(error, dict) else None
                raise ValueError(f"Fixture MCP rejected {method} (code {code if type(code) is int else 'unknown'})")
            if "result" not in message:
                raise ValueError(f"Fixture MCP omitted result for {method}")
            return message["result"]
        raise TimeoutError(f"Timed out awaiting fixture MCP {method}")

    def list_tools(self):
        tools = []
        cursors = set()
        wire, canonical = [], []
        params = {}
        for _ in range(MAX_CATALOG_PAGES):
            page = self.request("tools/list", params)
            if not isinstance(page, dict) or not isinstance(page.get("tools"), list):
                raise ValueError("Invalid fixture tools/list result")
            wire.append(self.last_response)
            canonical.append(canonical_json(json.loads(self.last_response)))
            tools.extend(page["tools"])
            cursor = page.get("nextCursor")
            if cursor is None:
                self.catalog_diagnostics = {
                    "pages": len(wire),
                    "wire_responses": fingerprint("".join(wire)),
                    "canonical_response_lines": fingerprint("\n".join(canonical) + "\n"),
                    "initialize_instructions": measure(self.instructions),
                }
                return normalize_catalog(tools)
            if not isinstance(cursor, str) or not cursor or cursor in cursors:
                raise ValueError("Invalid or repeated fixture catalog cursor")
            cursors.add(cursor)
            params = {"cursor": cursor}
        raise ValueError("Fixture catalog exceeded the page limit")
