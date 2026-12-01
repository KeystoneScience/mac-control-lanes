#!/usr/bin/env python3
"""MCP stdio lane on another Mac, reached over SSH, that tolerates that Mac being offline.

usage: ssh-mcp-client.py HOST COMMAND [ARGS...]
       ssh-mcp-client.py --cache-path HOST COMMAND [ARGS...]

The other Mac is not always online. This
proxy answers the MCP handshake itself, so the server never shows as "failed"
when the Mac is offline:
  - initialize and tools/list are answered from a cache of the last real
    connection (~/.cache/mac-control-lanes/remote-mcp/), with a note in the
    server instructions that the Mac may be offline;
  - SSH connects lazily, on the first tool call (or in the background when the
    cache is only a seed or missing);
  - when the Mac is unreachable, a tool call returns a normal tool error that
    says the Mac is offline, so the model can tell the user; a later call
    reconnects automatically;
  - after each connection the cache is refreshed, and tools/list_changed is
    sent if the tool list differs from what the client was given.
Once connected, messages pass through unchanged in both directions, except
tools/list: the proxy asks for the tool list itself as part of connecting and
answers the client from that. It never has a request of its own in flight
alongside the client's, because Peekaboo MCP 4.9.9 mixes two replies written at
the same time into unreadable output, which would leave the client waiting.
"""
import collections
import copy
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import threading
import time

CACHE_REFRESH_AFTER = float(os.environ.get("MCL_REMOTE_CACHE_REFRESH_AFTER", "600"))  # seconds
INIT_WAIT = 5.0           # no cache: how long initialize waits for a live handshake
RETRY_AFTER = 5.0         # after a failure, calls this soon fail immediately
CACHE_DIR = os.path.expanduser(os.environ.get("MCL_REMOTE_CACHE_DIR") or "~/.cache/mac-control-lanes/remote-mcp")
SSH = os.environ.get("AGENT_REMOTE_SSH_TEST_BINARY") or "/usr/bin/ssh"   # test hook only
NETWORK_ERRORS = (
    "timed out", "no route to host", "could not resolve", "connection refused",
    "network is unreachable", "host is down", "connection closed by",
    "connection reset", "broken pipe", "nodename nor servname",
)


def cache_path_for(host, remote_command):
    digest = hashlib.sha256(f"{host}\0{remote_command}".encode()).hexdigest()[:12]
    words = re.sub(r"[^A-Za-z0-9]+", "-", remote_command.rsplit("/", 1)[-1]).strip("-")
    return os.path.join(CACHE_DIR, f"{host}-{words}-{digest}.json"[:150])


args = sys.argv[1:]
print_cache_path = bool(args) and args[0] == "--cache-path"
if print_cache_path:
    args = args[1:]
if len(args) < 2:
    raise SystemExit(__doc__.split("\n\n")[1])
host = args[0]
remote_command = " ".join(shlex.quote(value) for value in args[1:])
cache_path = cache_path_for(host, remote_command)
if print_cache_path:
    print(cache_path)
    raise SystemExit(0)
label = os.environ.get("AGENT_REMOTE_LABEL") or host
try:
    SSH_CONNECT_TIMEOUT = max(1, min(60, int(os.environ.get("AGENT_REMOTE_TIMEOUT") or "10")))
except ValueError:
    SSH_CONNECT_TIMEOUT = 10
CONNECT_WAIT = SSH_CONNECT_TIMEOUT + 20.0   # a tool call waits this long for SSH plus the lane's server to start

LANE_NOTE = (
    f"Remote lane on {label} over SSH (not always online). "
    "If offline, note it and continue with other work rather than retrying; a later call reconnects automatically."
)


def log(message):
    try:
        sys.stderr.write(f"[ssh-mcp-client {host}] {message}\n")
        sys.stderr.flush()
    except Exception:
        pass


def encode(message):
    return (json.dumps(message, separators=(",", ":")) + "\n").encode()


out_lock = threading.Lock()


def to_client(data):
    if isinstance(data, dict):
        data = encode(data)
    with out_lock:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()


def load_cache():
    try:
        with open(cache_path) as handle:
            data = json.load(handle)
        if isinstance(data.get("initialize"), dict) and isinstance(data.get("tools"), dict):
            return data
    except Exception:
        pass
    return None


live_results = {}   # initialize / tools results seen from a real connection


def save_cache(**updates):
    """Record live results; write the cache once both halves are real."""
    global cache
    live_results.update(updates)
    if "initialize" not in live_results or "tools" not in live_results:
        return
    data = {
        "initialize": live_results["initialize"],
        "tools": live_results["tools"],
        "updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    try:
        os.makedirs(CACHE_DIR, mode=0o700, exist_ok=True)
        temp = f"{cache_path}.{os.getpid()}.{threading.get_ident()}.tmp"
        with open(temp, "w") as handle:
            json.dump(data, handle)
        os.replace(temp, cache_path)
    except Exception as error:
        try:
            os.unlink(temp)
        except Exception:
            pass
        log(f"could not save cache: {error}")
    cache = data


def cache_age():
    try:
        return time.time() - os.path.getmtime(cache_path)
    except OSError:
        return float("inf")


def tools_signature(tools_result):
    names = sorted(tool.get("name", "") for tool in (tools_result or {}).get("tools", []))
    return json.dumps(names)


lock = threading.RLock()
changed = threading.Condition(lock)
state = "offline"          # offline | connecting | online
conn = None
last_failure = float("-inf")   # no failure yet; time.monotonic() starts near 0 in this Python
last_reason = ""
client_init_params = None
client_initialized = False
served_signature = None    # tool names the client was given while not online
pending = {}               # client request id -> (method, tool name), forwarded to the remote
shutting_down = False
cache = load_cache()
next_id = 0


class Connection:
    def __init__(self):
        global next_id
        next_id += 1
        self.init_id = f"ssh-mcp-client-init-{next_id}"
        self.tools_id = f"ssh-mcp-client-tools-{next_id}"
        self.init_result = None
        self.timed_out = False
        self.tools_result = None   # live tool list; None until known, or once the remote says it changed
        self.refresh_only = False  # started only to refresh the cache; closed once that is done
        self.stderr_tail = collections.deque(maxlen=12)
        self.write_lock = threading.Lock()
        self.proc = subprocess.Popen(
            [
                SSH, "-T",
                "-o", "BatchMode=yes",
                "-o", "ControlMaster=no",
                "-o", "ControlPath=none",
                "-o", "ControlPersist=no",
                "-o", f"ConnectTimeout={SSH_CONNECT_TIMEOUT}",
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3",
                host, remote_command,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
        )
        self.stderr_thread = threading.Thread(target=self.read_stderr, daemon=True)
        self.stderr_thread.start()
        threading.Thread(target=self.read_stdout, daemon=True).start()
        threading.Thread(target=self.watchdog, daemon=True).start()
        params = copy.deepcopy(client_init_params) if client_init_params else {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "ssh-mcp-client", "version": "2"},
        }
        self.send({"jsonrpc": "2.0", "id": self.init_id, "method": "initialize", "params": params})

    def send(self, data):
        if isinstance(data, dict):
            data = encode(data)
        try:
            with self.write_lock:
                self.proc.stdin.write(data)
                self.proc.stdin.flush()
            return True
        except Exception:
            return False

    def close(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass

    def kill(self):
        try:
            self.proc.kill()
        except Exception:
            pass

    def watchdog(self):
        time.sleep(CONNECT_WAIT)
        with lock:
            stuck = conn is self and state == "connecting"
        if stuck:
            self.timed_out = True
            self.kill()

    def read_stderr(self):
        for raw in self.proc.stderr:
            line = raw.decode(errors="replace").rstrip()
            if line:
                self.stderr_tail.append(line)
                log(line)

    def read_stdout(self):
        for line in self.proc.stdout:
            try:
                message = json.loads(line)
            except Exception:
                if line.strip():
                    log(f"ignored {len(line)} bytes of output that is not JSON")
                continue
            if not isinstance(message, dict):
                continue
            message_id = message.get("id")
            if message_id == self.init_id:
                on_remote_initialized(self, message)
                continue
            if message_id == self.tools_id:
                on_remote_tools(self, message)
                continue
            with lock:
                if conn is not self:
                    continue
                if message.get("method") == "notifications/tools/list_changed":
                    self.tools_result = None   # the client's next tools/list is forwarded
                elif "method" not in message and message_id is not None:
                    method = (pending.pop(message_id, None) or (None, None))[0]
                    if method == "tools/list" and isinstance(message.get("result"), dict):
                        self.tools_result = message["result"]
                        save_cache(tools=message["result"])
            to_client(line)
        try:
            self.proc.wait(timeout=5)
        except Exception:
            pass
        self.stderr_thread.join(timeout=1)
        on_remote_lost(self)

    def failure_reason(self):
        lines = [line for line in self.stderr_tail if not line.startswith("[ssh-mcp-client")]
        code = self.proc.returncode
        text = " ".join(lines[-3:]).strip()
        lowered = text.lower()
        if self.timed_out:
            return "offline", f"no answer within {int(CONNECT_WAIT)} seconds"
        if code == 255 or any(word in lowered for word in NETWORK_ERRORS) or not text:
            detail = next((line for line in reversed(lines) if line.lower().startswith("ssh:")), text)
            return "offline", detail or "SSH could not reach it"
        return "server", f"the lane's server there exited (code {code}): {lines[-1][:300]}"


def on_remote_initialized(connection, message):
    with lock:
        if conn is not connection:
            return
        if not isinstance(message.get("result"), dict):
            connection.stderr_tail.append(f"initialize failed: {json.dumps(message.get('error'))[:300]}")
            connection.kill()
            return
        connection.init_result = message["result"]
        save_cache(initialize=message["result"])
        connection.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        connection.send({"jsonrpc": "2.0", "id": connection.tools_id, "method": "tools/list", "params": {}})
        # Still "connecting": nothing from the client is forwarded until this
        # tools/list is answered, so the two replies cannot be written together.


def on_remote_tools(connection, message):
    """The reply to the proxy's own tools/list completes the connection."""
    global state, served_signature, conn
    with lock:
        if conn is not connection:
            return
        notify = False
        if isinstance(message.get("result"), dict):
            connection.tools_result = message["result"]
            save_cache(tools=message["result"])
            stale = served_signature is not None and served_signature != tools_signature(message["result"])
            served_signature = None
            notify = stale and client_initialized
        state = "online"
        changed.notify_all()
        if connection.refresh_only and not pending:
            # Background cache refresh done and nothing else needs this lane: close it so idle
            # sessions hold no SSH connection or remote process.
            conn = None
            state = "offline"
            changed.notify_all()
            connection.close()
            connection.kill()
            return
    log("connected")
    if notify:
        to_client({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})


def offline_text(tool_name=None):
    what = f"`{tool_name}`" if tool_name else "this request"
    if last_reason.startswith("server:"):
        return (
            f"The {label} is reachable, but {what} could not run because "
            f"{last_reason[len('server:'):].strip()}. Tell the user this lane is unavailable "
            "right now; do not keep retrying."
        )
    reason = last_reason[len("offline:"):].strip() if last_reason.startswith("offline:") else last_reason
    return (
        f"The {label} is offline or unreachable right now, so {what} is unavailable"
        f"{f' ({reason})' if reason else ''}. Tell the user this lane is unavailable "
        f"because the {label} is offline; do not keep retrying. It reconnects "
        "automatically on a later call once that Mac is back online."
    )


def offline_reply(message_id, method, tool_name=None):
    if method == "tools/call":
        return {
            "jsonrpc": "2.0",
            "id": message_id,
            "result": {"content": [{"type": "text", "text": offline_text(tool_name)}], "isError": True},
        }
    return {"jsonrpc": "2.0", "id": message_id, "error": {"code": -32000, "message": offline_text()}}


def on_remote_lost(connection):
    global state, conn, last_failure, last_reason
    with lock:
        if conn is not connection:
            return
        kind, reason = connection.failure_reason()
        was_online = state == "online"
        conn = None
        state = "offline"
        last_failure = time.monotonic()
        last_reason = f"{kind}: {reason}"
        lost = list(pending.items())
        pending.clear()
        changed.notify_all()
    if not shutting_down:
        log(("disconnected: " if was_online else "unavailable: ") + reason)
    for message_id, (method, tool_name) in lost:
        if method == "tools/list":
            with lock:
                result = cached_tools()
            to_client({"jsonrpc": "2.0", "id": message_id, "result": result})
        else:
            to_client(offline_reply(message_id, method, tool_name))


def start_connect():
    """Start a connection attempt; call with the lock held."""
    global state, conn
    if state != "offline":
        return
    conn = Connection()
    state = "connecting"
    changed.notify_all()


def wait_online(timeout, retry=True):
    deadline = time.monotonic() + timeout
    with lock:
        if conn is not None:
            conn.refresh_only = False   # a real request is waiting on this connection
        if state == "offline":
            if retry and time.monotonic() - last_failure >= RETRY_AFTER:
                start_connect()
            else:
                return False
        while state == "connecting":
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            changed.wait(remaining)
        return state == "online"


def forward(message, line, method=None):
    """Send a client request to the remote; call with the lock held while online."""
    conn.refresh_only = False   # a real request: keep this connection
    message_id = message.get("id")
    if message_id is not None and "method" in message:
        pending[message_id] = (method or message["method"], (message.get("params") or {}).get("name"))
    if not conn.send(line) and message_id is not None:
        pending.pop(message_id, None)
        return False
    return True


def with_note(result):
    result = copy.deepcopy(result)
    existing = result.get("instructions") or ""
    result["instructions"] = f"{existing}\n\n{LANE_NOTE}" if existing else LANE_NOTE
    tools = result.setdefault("capabilities", {}).setdefault("tools", {})
    tools["listChanged"] = True
    return result


def handle_initialize(message):
    global client_init_params
    with lock:
        client_init_params = message.get("params") or {}
        have_real_cache = cache is not None and not cache.get("seed")
        if not have_real_cache:
            start_connect()   # seed or no cache: refresh in the background
        elif cache_age() > CACHE_REFRESH_AFTER and state == "offline":
            # Serve the cache now; refresh it in the background so instructions and tools
            # changed on the other Mac reach the next session even if this one never calls the lane.
            start_connect()
            if conn is not None:
                conn.refresh_only = True
    live = None
    if cache is None:
        wait_online(INIT_WAIT, retry=False)
        with lock:
            live = conn.init_result if conn else None
    if live is not None:
        result = live
    elif cache is not None:
        result = cache["initialize"]
    else:
        result = {
            "protocolVersion": client_init_params.get("protocolVersion", "2025-06-18"),
            "capabilities": {"tools": {"listChanged": True}},
            "serverInfo": {"name": f"ssh-mcp-client ({label})", "version": "2"},
        }
    to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": with_note(result)})


def cached_tools():
    """The cached tool list, remembered so a different live list is announced. Lock held."""
    global served_signature
    result = cache["tools"] if cache is not None else {"tools": []}
    served_signature = tools_signature(result)
    return result


def handle_tools_list(message, line):
    paged = bool((message.get("params") or {}).get("cursor"))
    with lock:
        online = state == "online" and conn is not None
        live = conn.tools_result if online else None
        if online and (paged or live is None):
            # A later page, or the remote said its list changed: ask the remote.
            if forward(message, line, method="tools/list-page" if paged else None):
                return
        result = live if live is not None else cached_tools()
    to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": result})


def handle_call(message, line):
    tool_name = (message.get("params") or {}).get("name")
    if wait_online(CONNECT_WAIT + 2):   # just past the watchdog, so its reason is the one reported
        with lock:
            if state == "online" and conn is not None and forward(message, line):
                return
    to_client(offline_reply(message.get("id"), "tools/call", tool_name))


EMPTY_LISTS = {
    "resources/list": {"resources": []},
    "resources/templates/list": {"resourceTemplates": []},
    "prompts/list": {"prompts": []},
    "ping": {},
}

try:
    for line in sys.stdin.buffer:
        try:
            message = json.loads(line)
        except Exception:
            continue
        if not isinstance(message, dict):
            continue
        method = message.get("method")
        message_id = message.get("id")
        if method == "initialize":
            handle_initialize(message)
        elif method == "notifications/initialized":
            client_initialized = True   # the proxy initializes the remote itself
        elif method == "tools/list":
            handle_tools_list(message, line)
        elif method == "tools/call" and message_id is not None:
            threading.Thread(target=handle_call, args=(message, line), daemon=True).start()
        else:
            with lock:
                online = state == "online" and conn is not None
                if online and (method is None or message_id is None):
                    conn.send(line)          # notifications and replies to server requests
                    continue
                if online and forward(message, line):
                    continue
            if message_id is None or method is None:
                continue
            if method in EMPTY_LISTS:
                to_client({"jsonrpc": "2.0", "id": message_id, "result": EMPTY_LISTS[method]})
            else:
                to_client(offline_reply(message_id, method))
except KeyboardInterrupt:
    pass
finally:
    with lock:
        shutting_down = True
        current = conn
        was_online = state == "online"
    if current is not None:
        current.close()
        try:
            # A live lane gets a moment to exit cleanly; a pending attempt is dropped.
            current.proc.wait(timeout=5 if was_online else 0.2)
        except Exception:
            current.kill()
