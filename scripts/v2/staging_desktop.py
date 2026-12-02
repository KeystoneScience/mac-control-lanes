"""Opt-in, exact-window TextEdit check through the packaged broker and lanesctl."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import uuid

from staging_transport import Client, Failure, child, require


class Skip(Exception):
    pass


def until(probe, detail, seconds=8):
    deadline = time.monotonic() + seconds
    while True:
        result = probe()
        if result:
            return result
        require(time.monotonic() < deadline, detail)
        time.sleep(0.15)


def edit(client, app_path):
    def call(name, **arguments):
        result = client.request("tools/call", {"name": name, "arguments": arguments})
        data = result.get("structuredContent", {})
        require(not result.get("isError"), f"{name}: {data.get('error', 'staging call not verified')}")
        return data, "\n".join(block["text"] for block in result["content"] if block.get("type") == "text")

    status, _ = call("status")
    grants = status["permissions"]
    names = {"accessibility": "Accessibility", "screenRecording": "Screen & System Audio Recording"}
    missing = [label for key, label in names.items() if grants.get(key) != "granted"]
    if missing:
        raise Skip(f"Accessibility={grants.get('accessibility', 'unknown')}; Screen Recording={grants.get('screenRecording', 'unknown')}. "
                   f"In System Settings → Privacy & Security → {' and '.join(missing)}, enable {app_path}. Rerun --desktop.")
    if status.get("sessionState") != "active":
        raise Skip("GUI session is " + str(status.get("sessionState", "unknown")) + "; unlock and rerun --desktop.")

    def apps():
        return [r["app"] for r in call("manage", op="app.list")[0]["result"] if r["bundleId"] == "com.apple.TextEdit"]

    if apps():
        raise Skip("TextEdit is already running; leave the user's session untouched. Rerun when it is closed.")
    scratch = Path(tempfile.mkdtemp(prefix="mcl-textedit-", dir="/tmp"))
    title = "MCL-" + uuid.uuid4().hex[:16]
    seed, insertion = "doc-" + uuid.uuid4().hex[:16], "-verified"
    document = scratch / (title + ".txt")
    document.write_text(seed, encoding="utf-8")
    window = None
    verified_close = False

    def windows():
        handles = apps()
        require(len(handles) <= 1, "Ambiguous TextEdit process; refusing to target it")
        if not handles:
            return []
        rows = call("manage", op="window.list", app=handles[0])[0]["result"]
        return [row["window"] for row in rows if row["bundleId"] == "com.apple.TextEdit"]

    def inspect(handle):
        metadata, outline = call("observe", window=handle)
        require(metadata.get("window") == handle and metadata.get("coverage") == "exact_ax" and
                re.search(r'^ *[\w.-]+ win "?' + re.escape(title) + r'(?:\.txt)?"?(?= |$)', outline, re.M), "Scratch window identity not verified")
        return metadata, outline

    def bind(expected):
        metadata, outline = inspect(window)
        refs = re.findall(r"^\s*([\w.-]+) edit [^\n]*?=" + re.escape(expected) + r"(?=\s|$)", outline, re.M)
        require(metadata.get("inputReceipt") is True and metadata.get("complete") is True and len(refs) == 1,
                "No complete, exact input receipt for the scratch text area")
        return metadata["receipt"], refs[0]

    def act(op, text, **fields):
        receipt, ref = bind(seed)
        result = call("act", receipt=receipt, requestID=str(uuid.uuid4()), steps={"op": op, "ref": ref, "text": text, **fields})[0]
        steps = result.get("steps", [])
        require(result.get("targetHandle") == window and result.get("baseReceipt") == receipt and len(steps) == 1 and
                steps[0].get("tier") == 1 and steps[0].get("outcome") == "verified_effect", "Background AX effect not verified; not retrying")

    try:
        subprocess.run(["/usr/bin/open", "-g", "-a", "/System/Applications/TextEdit.app", "-n", document,
                        "--args", "-ApplePersistenceIgnoreState", "YES"], check=True, timeout=8)
        handles = until(windows, "Scratch TextEdit window did not appear")
        require(len(handles) == 1, "Not exactly one new TextEdit window; refusing input")
        inspect(handles[0])
        window = handles[0]
        act("select_text", seed, edge="after")
        act("type", insertion, mode="insert")
        bind(seed + insertion)
        until(lambda: document.read_text(encoding="utf-8") == seed + insertion,
              "TextEdit has not autosaved; refusing to trigger a save dialog", seconds=30)
    finally:
        try:
            if window is not None and window in windows():
                _, outline = inspect(window)
                disk = document.read_text(encoding="utf-8")
                require(disk in (seed, seed + insertion) and re.search(r"^\s*[\w.-]+ edit [^\n]*?=" + re.escape(disk) + r"(?=\s|$)", outline, re.M),
                        "Scratch document has unverified changes; not closing it")
                call("manage", op="window.close", window=window, requestID=str(uuid.uuid4()))
                until(lambda: window not in windows(), "Scratch window closure not verified")
                verified_close = True
        finally:
            if verified_close:
                document.unlink()
                scratch.rmdir()
            else:
                print(f"Scratch close unconfirmed. Inspect {document}; no global close, quit or retry was sent.", flush=True)
    require(verified_close, "Scratch window closure not verified")
    return "Exact-window background AXSelectedText insert, fresh AX + disk readback, verified close"


def run(app, bundle_id, root, env):
    support = Path(env["HOME"]) / "Library/Application Support" / bundle_id
    support.mkdir(mode=0o700, parents=True)
    identity, token = str(uuid.uuid4()), base64.b64encode(os.urandom(32)).decode()
    token_file = root / "client.token"
    token_file.write_text(token)
    digest = hashlib.sha256(token.encode()).hexdigest()
    (support / "paired-clients.json").write_text(json.dumps({"clients": {digest: identity}, "paused": False}))
    env = {**env, "MCL_CLIENT_ID": identity, "MCL_TOKEN_FILE": str(token_file), "MCL_STATE_DIR": str(support)}
    policy = '(version 1)(allow default)(deny file-write*)(allow file-write* (subpath (param "ROOT")) (literal "/dev/null"))'
    command = ["/usr/bin/sandbox-exec", "-D", "ROOT=" + str(root.resolve()), "-p", policy, app / "Contents/MacOS/MacControlLanes"]
    socket = Path(env["MCL_STATE_DIR"]) / "broker.sock"
    require(len(os.fsencode(socket)) <= 100, "Private staging socket path is too long")
    with child(command, env, root) as broker:
        def ready():
            require(broker.poll() is None, "Private staging broker exited before creating its socket")
            return socket.is_socket()
        until(ready, "Private staging broker socket not ready")
        with child([app / "Contents/Helpers/lanesctl", "mcp", "--engine", "native", "--lane", "desktop", "--socket", socket], env, root) as relay:
            client = Client(relay, mcp=True)
            result = client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "staging", "version": "1"}})
            require(result.get("protocolVersion") == "2025-11-25", "MCP handshake failed")
            client.send({"method": "notifications/initialized"})
            return edit(client, app)
