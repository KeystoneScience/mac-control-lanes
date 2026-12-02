import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class TabGroupsPackagingTests(unittest.TestCase):
    def test_stages_only_the_verified_companion(self):
        with tempfile.TemporaryDirectory() as raw:
            app = Path(raw) / "MacControlLanes.app"
            resources = app / "Contents/Resources"
            resources.mkdir(parents=True)
            subprocess.run([sys.executable, ROOT / "scripts/v2/bundle.py", "stage-tab-groups", app], check=True)
            staged = resources / "tab-groups-extension"
            self.assertEqual(sorted(path.name for path in staged.iterdir()), ["background.js", "manifest.json"])
            self.assertEqual(staged.stat().st_mode & 0o777, 0o700)
            for path in staged.iterdir():
                self.assertEqual(path.stat().st_mode & 0o777, 0o644)
                self.assertEqual(path.read_bytes(), (ROOT / "extension/tab-groups" / path.name).read_bytes())
            manifest = json.loads((staged / "manifest.json").read_bytes())
            digest = hashlib.sha256(base64.b64decode(manifest["key"], validate=True)).hexdigest()[:32]
            self.assertEqual(digest.translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop")),
                             "pgphdhhfjbhnejoolakoajndccakmdbe")
            self.assertEqual(manifest["manifest_version"], 3)
            self.assertEqual(manifest["background"]["service_worker"], "background.js")
            self.assertEqual(set(manifest["permissions"]), {"tabs", "tabGroups", "nativeMessaging"})
