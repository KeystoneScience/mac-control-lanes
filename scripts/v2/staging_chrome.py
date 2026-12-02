"""Direct CDP against one disposable Chrome; no discovery, debugging listener or existing browser."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import re
import threading
import time
from urllib.parse import parse_qs
import uuid

from staging_transport import Client, child, require


def run(chrome, root, env):
    page_path = "/" + uuid.uuid4().hex
    page = ('<!doctype html><title>Staging form</title><form method="post">'
            '<label>Display name<input id="display" name="display"></label>' + ''.join(
                f'<label><input type="checkbox" id="c{i}" name="c{i}">Option {i}</label>' for i in range(60)) +
            '<button id="save">Save</button></form>').encode()
    saved = threading.Event()
    submissions = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            if self.path != page_path:
                return self.send_error(404)
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Security-Policy", "default-src 'none'; form-action 'self'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(page)

        def do_POST(self):
            if self.path != page_path or not (0 < int(self.headers.get("Content-Length", 0)) < 4096):
                return self.send_error(400)
            self.connection.settimeout(2)
            submissions.append(parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode()))
            self.send_response(204)
            self.end_headers()
            saved.set()

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            profile = root / "disposable Chrome profile"
            profile.mkdir(mode=0o700)
            command = ["/bin/sh", "-c", 'exec 3<&0 4>&1; exec "$@" </dev/null >/dev/null', "staging", chrome,
                       "--headless=new", "--remote-debugging-pipe", "--user-data-dir=" + str(profile),
                       "--use-mock-keychain", "--password-store=basic", "--disable-sync", "--disable-extensions",
                       "--disable-component-update", "--disable-background-networking", "--disable-breakpad",
                       "--no-first-run", "--no-default-browser-check", "--no-proxy-server",
                       "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1", "about:blank"]
            with child(command, env, root) as process:
                client = Client(process)
                version = client.request("Browser.getVersion")["product"]
                match = re.fullmatch(r"(?:Headless)?Chrome/(\d+)\.[\d.]+", version)
                require(match and int(match[1]) >= 158, "Expected Chrome 158 or later; got " + version)
                target = client.request("Target.createTarget", {"url": "about:blank"})["targetId"]
                session = client.request("Target.attachToTarget", {"targetId": target, "flatten": True})["sessionId"]

                def cdp(method, params=None):
                    return client.request(method, params, sessionId=session)

                url = f"http://127.0.0.1:{server.server_port}{page_path}"
                navigation = cdp("Page.navigate", {"url": url})
                require(not navigation.get("errorText"), "Fixture navigation failed: " + str(navigation.get("errorText")))
                cdp("Accessibility.enable")
                deadline = time.monotonic() + 8
                while True:
                    nodes = cdp("Accessibility.getFullAXTree")["nodes"]
                    roles = [(node.get("role", {}).get("value"), node.get("name", {}).get("value")) for node in nodes if not node.get("ignored")]
                    if (sum(role == "checkbox" for role, _ in roles) == 60 and ("textbox", "Display name") in roles and
                            ("button", "Save") in roles):
                        break
                    require(time.monotonic() < deadline, "Live AX tree did not expose all 62 controls")
                    time.sleep(0.1)
                document = cdp("DOM.getDocument")["root"]["nodeId"]

                def element(selector):
                    node = cdp("DOM.querySelector", {"nodeId": document, "selector": selector})["nodeId"]
                    require(node > 0, "Missing fixture control")
                    return {"nodeId": node}

                def click(selector):
                    control = element(selector)
                    cdp("DOM.scrollIntoViewIfNeeded", control)
                    quad = cdp("DOM.getBoxModel", control)["model"]["border"]
                    for kind in ("mousePressed", "mouseReleased"):
                        cdp("Input.dispatchMouseEvent", {"type": kind, "x": sum(quad[::2])/4, "y": sum(quad[1::2])/4,
                                                         "button": "left", "clickCount": 1})

                cdp("DOM.focus", element("#display"))
                cdp("Input.insertText", {"text": "Staging sample"})
                click("#c59")
                click("#save")
                require(saved.wait(5) and submissions == [{"display": ["Staging sample"], "c59": ["on"]}], "Independent HTTP form submission did not match")
                client.request("Browser.close")
                require(process.wait(timeout=5) == 0, "Chrome did not exit cleanly")
            return version + "; full AX tree, 60 checkboxes, verified Save"
        finally:
            server.shutdown()
            thread.join(2)
