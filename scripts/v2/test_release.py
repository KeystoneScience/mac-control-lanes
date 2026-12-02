import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import bundle


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)

    def test_staging_does_not_follow_alias_to_install_directory(self):
        forbidden = self.work / "Applications"
        forbidden.mkdir()
        alias = self.work / "innocent-name"
        alias.symlink_to(forbidden, target_is_directory=True)
        with self.assertRaises(SystemExit):
            bundle.output_dir(str(alias / "new"), "dev")
        self.assertEqual(list(forbidden.iterdir()), [])

    def test_existing_unowned_directory_is_not_adopted(self):
        (self.work / "important").touch()
        with self.assertRaises(SystemExit):
            bundle.output_dir(str(self.work), "release")
        self.assertFalse((self.work / ".mcl-build-root").exists())

    def test_no_release_fallback(self):
        for identity, team in (("", ""), ("-", "ABCDEFGHIJ"), ("not-an-identity", "short")):
            with self.subTest(identity=identity):
                env = {**os.environ, "SIGNING_IDENTITY": identity, "TEAM_ID": team}
                dest = self.work / "release"
                proc = subprocess.run([bundle.ROOT / "build.sh", "release", dest], env=env, capture_output=True)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(dest.exists())

    def test_dev_signing_overrides_are_validated_before_output(self):
        cases = ({"SIGNING_IDENTITY": "Developer ID Application: Example", "TEAM_ID": ""},
                 {"SIGNING_IDENTITY": "Developer ID Application: Example", "TEAM_ID": "short"},
                 {"SIGNING_IDENTITY": "", "TEAM_ID": "lowercase1"})
        for overrides in cases:
            with self.subTest(**overrides):
                env = {**os.environ, **overrides}
                dest = self.work / "dev"
                proc = subprocess.run([bundle.ROOT / "build.sh", "dev", dest], env=env, capture_output=True)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(dest.exists())

    def test_authorization_plugin_linkage_policy(self):
        allowed = sorted(bundle.AUTHPLUGIN_DYLIBS)
        bundle.check_authplugin_linkage(allowed, ["_AuthorizationPluginCreate"])
        security = "/System/Library/Frameworks/Security.framework/Versions/A/Security"
        bundle.check_authplugin_linkage([security, "/usr/lib/libSystem.B.dylib"], ["_AuthorizationPluginCreate"])
        rejected = (
            (allowed + ["/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"], ["_AuthorizationPluginCreate"]),
            (allowed + ["/System/Library/Frameworks/ScreenCaptureKit.framework/Versions/A/ScreenCaptureKit"], ["_AuthorizationPluginCreate"]),
            (allowed + ["/System/Library/Frameworks/Virtualization.framework/Versions/A/Virtualization"], ["_AuthorizationPluginCreate"]),
            (allowed + ["@rpath/libswiftCore.dylib"], ["_AuthorizationPluginCreate"]),
            (allowed + ["/usr/lib/swift/libswiftCore.dylib"], ["_AuthorizationPluginCreate"]),
            (["/usr/lib/libSystem.B.dylib"], ["_AuthorizationPluginCreate"]),
            (allowed, ["_AuthorizationPluginCreate", "_mclQueryBrokerUnlockLease"]),
            (allowed, []),
        )
        for dylibs, exports in rejected:
            with self.subTest(dylibs=dylibs[-1:], exports=exports):
                with self.assertRaises(SystemExit):
                    bundle.check_authplugin_linkage(dylibs, exports)

    def test_nested_code_policy(self):
        for mode_id in (bundle.BASE_ID, bundle.BASE_ID + ".dev"):
            with self.subTest(bundle_id=mode_id):
                policies = bundle.nested_info(mode_id, "2.0.0", "42")
                guardian = policies[bundle.GUARDIAN_APP + "/Contents/Info.plist"]
                plugin = policies[bundle.AUTHPLUGIN_BUNDLE + "/Contents/Info.plist"]
                self.assertEqual(guardian["CFBundleIdentifier"], mode_id + ".guardian")
                self.assertIs(guardian["LSUIElement"], True)
                self.assertEqual((guardian["CFBundlePackageType"], guardian["CFBundleVersion"]), ("APPL", "42"))
                self.assertEqual(plugin["CFBundleIdentifier"], mode_id + ".authplugin")
                self.assertEqual((plugin["CFBundlePackageType"], plugin["CFBundleExecutable"]), ("BNDL", "MCLAuthorizationPlugin"))
                self.assertEqual((plugin["CFBundleShortVersionString"], plugin["CFBundleVersion"]), ("2.0.0", "42"))
                self.assertNotIn("__", json.dumps(plugin))
                self.assertEqual(bundle.signing_identifier(mode_id, bundle.GUARDIAN), mode_id + ".guardian")
                self.assertEqual(bundle.signing_identifier(mode_id, bundle.AUTHPLUGIN), mode_id + ".authplugin")
                self.assertEqual(bundle.signing_identifier(mode_id, "Contents/Helpers/lanesctl"), mode_id + ".lanesctl")
                self.assertEqual(bundle.signing_identifier(mode_id, "Contents/MacOS/MacControlLanes"), mode_id)

    def test_notarization_without_key_never_creates_output(self):
        env = {key: value for key, value in os.environ.items() if not key.startswith("ASC_")}
        proc = subprocess.run([bundle.ROOT / "scripts/v2/notarize.sh", self.work], env=env, capture_output=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_manifest_authenticates_exact_bytes_and_asset_inventory(self):
        script = self.work / "scripts/v2/verify-metadata.sh"
        script.parent.mkdir(parents=True)
        shutil.copy2(bundle.ROOT / "scripts/v2/verify-metadata.sh", script)
        pub = self.work / "packaging/update-root.pem"; pub.parent.mkdir()
        key = self.work / "ephemeral-test-key.pem"
        openssl = "/usr/bin/openssl"
        def ssl(*args):
            return subprocess.run([openssl, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout
        ssl("genrsa", "-out", key, "3072")
        ssl("rsa", "-in", key, "-pubout", "-out", pub)
        pin = hashlib.sha256(ssl("rsa", "-in", key, "-pubout", "-outform", "DER")).hexdigest()
        dist = self.work / "dist"; dist.mkdir()
        asset = dist / "MacControlLanes-2.0.0.zip"; asset.write_bytes(b"synthetic archive bytes")
        sha = bundle.digest(asset); sums = dist / "SHA256SUMS"
        sums.write_text(f"{sha}  {asset.name}\n")
        commit = "c" * 40; team = "ABCDEFGHIJ"; tag = "v2.0.0"
        manifest = dist / "release.json"
        manifest.write_text(json.dumps(dict(schema=1, channel="stable", bundleID=bundle.BASE_ID, team=team, tag=tag,
                                            version="2.0.0", build=2000, commit=commit, arch="arm64", asset=asset.name,
                                            bytes=asset.stat().st_size, sha256=sha, notaryID="12345678-1234-1234-1234-123456789abc")))
        sig = dist / "release.json.sig"
        ssl("dgst", "-sha256", "-sign", key, "-out", sig, manifest)
        def verify():
            return subprocess.run([script, dist, tag, commit], capture_output=True, env={**os.environ, "TEAM_ID": team,
                                   "MANIFEST_PUBLIC_KEY_SHA256": pin, "RELEASE_ARCH": "arm64"})
        result = verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        extra = dist / "extra.zip"; extra.touch()
        self.assertNotEqual(verify().returncode, 0); extra.unlink()
        for file in (manifest, asset, sums, sig):
            with self.subTest(file=file.name):
                original = file.read_bytes(); file.write_bytes(original + b" ")
                if file == sig:
                    file.write_bytes(bytes([original[0] ^ 1]) + original[1:])
                self.assertNotEqual(verify().returncode, 0); file.write_bytes(original)


if __name__ == "__main__":
    unittest.main()
