import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import staging_desktop


class DesktopFixture:
    def __init__(self):
        self.grants = {"accessibility": "granted", "screenRecording": "granted"}
        self.session = "active"
        self.running = False
        self.document = None
        self.actions = []
        self.unverified = False
        self.last_image_key = None

    def open(self, argv, **kwargs):
        self.document = next(arg for arg in argv if isinstance(arg, Path))
        self.running = True

    def request(self, method, params):
        name, args = params["name"], params["arguments"]
        data, text = {}, "fixture"
        content = [{"type": "text", "text": text}]
        if name == "status":
            data = {"permissions": self.grants, "sessionState": self.session}
        elif args.get("op") == "app.list":
            data = {"result": [{"app": "app", "bundleId": "com.apple.TextEdit"}] if self.running else []}
        elif args.get("op") == "window.list":
            data = {"result": [{"window": "win", "bundleId": "com.apple.TextEdit", "title": self.document.name, "onScreen": True}]}
        elif name == "observe":
            data = {"window": args["window"], "coverage": "exact_ax", "inputReceipt": True, "receipt": "receipt", "complete": True}
            text = f"fixture v1\nr1 win {self.document.name}\n r2 edit ={self.document.read_text()}"
            content = [{"type": "text", "text": text}]
            if "image" in args:
                crop = args["image"].get("crop")
                key = (self.document.read_text(), tuple(crop) if crop else None)
                info = {"width": 200 if crop else 640, "height": 120 if crop else 400}
                if crop:
                    info["cropOrigin"] = crop
                if key == self.last_image_key:
                    info["sameImage"] = True
                else:
                    self.last_image_key = key
                    content.append({"type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png"})
                data["image"] = info
        elif name == "act":
            step = args["steps"]
            self.actions.append(step["op"])
            if step["op"] == "type":
                self.document.write_text(self.document.read_text() + step["text"])
            data = {"targetHandle": "win", "baseReceipt": "receipt", "steps": [{"tier": 1, "outcome": "dispatched_unverified" if self.unverified else "verified_effect"}]}
        elif args.get("op") == "window.close":
            self.actions.append(args["op"])
            self.running = False
        else:
            raise AssertionError("Unexpected staging operation")
        return {"content": content, "structuredContent": data}


class StagingTests(unittest.TestCase):
    def test_no_open_or_edit_before_grants_active_session_and_empty_textedit(self):
        for condition in ("accessibility", "screenRecording", "session", "already_running"):
            client = DesktopFixture()
            if condition in client.grants:
                client.grants[condition] = "denied"
            elif condition == "session":
                client.session = "unknown"
            else:
                client.running = True
            with self.subTest(condition=condition), patch.object(staging_desktop.subprocess, "run") as opener:
                with self.assertRaises(staging_desktop.Skip):
                    staging_desktop.edit(client, "staged.app")
                opener.assert_not_called()
                self.assertFalse(client.actions)

    def test_exact_document_readback_and_no_replay_on_uncertain_action(self):
        for uncertain in (False, True):
            client = DesktopFixture()
            client.unverified = uncertain
            with self.subTest(uncertain=uncertain), tempfile.TemporaryDirectory() as temp:
                scratch = Path(temp) / "private"
                scratch.mkdir(mode=0o700)
                with patch.object(staging_desktop.tempfile, "mkdtemp", return_value=str(scratch)), patch.object(staging_desktop.subprocess, "run", side_effect=client.open):
                    if uncertain:
                        with self.assertRaisesRegex(staging_desktop.Failure, "not retrying"):
                            staging_desktop.edit(client, "staged.app")
                    else:
                        staging_desktop.edit(client, "staged.app")
                self.assertEqual(client.actions, ["select_text", "window.close"] if uncertain else ["select_text", "type", "window.close"])
                self.assertFalse(scratch.exists())
