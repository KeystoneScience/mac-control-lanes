import hashlib
import json
import os
import plistlib
import subprocess
import sys
import unittest

if __package__:
    from ._support import DEV, ROOT, isolated_env, private_root, unavailable
else:
    from _support import DEV, ROOT, isolated_env, private_root, unavailable


AUTOMATION = "com.apple.security.automation.apple-events"
VIRTUALIZATION = "com.apple.security.virtualization"
CODESIGN = "/usr/bin/codesign"
MACHO_MAGICS = {bytes.fromhex(magic) for magic in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}


def load_plist(path):
    with path.open("rb") as source:
        return plistlib.load(source)


def assert_agent_plist(test, info):
    test.assertIs(info["LSUIElement"], True)
    test.assertIs(info["NSSupportsAutomaticTermination"], False)
    test.assertEqual(info["CFBundleExecutable"], "MacControlLanes")
    test.assertEqual(info["CFBundlePackageType"], "APPL")


class PackagingPolicyTests(unittest.TestCase):
    def test_source_bundle_policy(self):
        info = ROOT / "packaging/Info.plist"
        if not info.is_file():
            unavailable(self, "Source packaging/Info.plist is not staged yet")
        assert_agent_plist(self, load_plist(info))

    def test_source_entitlements_are_disjoint_and_minimal(self):
        app = ROOT / "packaging/App.entitlements"
        vm = ROOT / "packaging/VM.entitlements"
        if not app.is_file() and not vm.is_file():
            unavailable(self, "Source packaging entitlement plists are not staged yet")
        for path, key in ((app, AUTOMATION), (vm, VIRTUALIZATION)):
            entitlements = load_plist(path)
            self.assertEqual(set(entitlements), {key})
            self.assertIs(entitlements[key], True)


class DevArtifactTests(unittest.TestCase):
    def setUp(self):
        if sys.platform != "darwin":
            unavailable(self, "macOS is required for local Mach-O verification")
        apps = [DEV / name for name in ("MacControlLanes.app", "MacControlLanes Dev.app")]
        built = [app for app in apps if app.exists()]
        if not built:
            unavailable(self, f"No app bundle under {DEV}; build out/dev first")
        self.assertEqual(len(built), 1, f"Ambiguous dev bundles: {built}")
        self.app = built[0]
        self.assertTrue(self.app.is_dir() and not self.app.is_symlink(), self.app)
        self.assertFalse(any(path.is_symlink() for path in self.app.rglob("*")), "Unexpected symlink in app bundle")
        self.root = private_root(self)
        self.env = isolated_env(self.root)
        self.contents = self.app / "Contents"

    def run_tool(self, *arguments, expected=0):
        result = subprocess.run(arguments, cwd=self.root, env=self.env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=25)
        if expected is None:
            self.assertGreater(result.returncode, 0, result.stderr)
        else:
            self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def verify(self, path, *, deep=False, expected=0):
        flags = ("--deep",) if deep else ()
        return self.run_tool(CODESIGN, "--verify", "--strict", *flags, "--all-architectures", str(path),
                             expected=expected)

    def nested_helpers(self):
        for name in ("lanesctl", "lanes-login"):
            yield self.contents / "Helpers" / name
        vm = self.contents / "Helpers/lanes-vm"
        if vm.exists() or vm.is_symlink() or os.environ.get("MCL_REQUIRE_VM") == "1":
            yield vm

    def test_bundle_info_and_signed_executable_layout(self):
        info = load_plist(self.contents / "Info.plist")
        assert_agent_plist(self, info)
        main = self.contents / "MacOS" / info["CFBundleExecutable"]
        for executable in (main, *self.nested_helpers()):
            with self.subTest(executable=executable.name):
                self.assertTrue(executable.is_file() and not executable.is_symlink(), executable)
                self.assertTrue(os.access(executable, os.X_OK), executable)
        shim = DEV / "bin/lanesctl"
        self.assertEqual(shim.resolve(strict=True), self.contents / "Helpers/lanesctl")

    def test_lanesctl_has_no_desktop_capture_or_vm_framework_dependency(self):
        dependencies = self.run_tool("/usr/bin/otool", "-L", self.contents / "Helpers/lanesctl").stdout.decode().splitlines()[1:]
        self.assertTrue(any(line.lstrip().startswith("/usr/lib/") for line in dependencies))
        for line in dependencies:
            self.assertNotRegex(line, r"/(?:AppKit|ScreenCaptureKit|Virtualization)\.framework/")

    def test_inside_out_signatures_and_entitlement_isolation(self):
        main = self.contents / "MacOS/MacControlLanes"
        expected = {main: AUTOMATION, **{helper: None for helper in self.nested_helpers()}}
        vm = self.contents / "Helpers/lanes-vm"
        if vm in expected:
            expected[vm] = VIRTUALIZATION
        macho_files = set()
        for path in self.contents.rglob("*"):
            if path.is_file() and not path.is_symlink():
                with path.open("rb") as binary:
                    if binary.read(4) in MACHO_MAGICS:
                        macho_files.add(path)
        self.assertLessEqual(set(expected), macho_files, "Missing signed Mach-O entrypoint")
        for binary in sorted(macho_files - {main}):
            self.verify(binary)
        self.verify(self.app, deep=True)
        for binary in sorted(macho_files):
            architectures = self.run_tool("/usr/bin/lipo", "-archs", str(binary)).stdout.decode().split()
            self.assertTrue(architectures, binary)
            for architecture in architectures:
                with self.subTest(binary=binary.relative_to(self.contents), architecture=architecture):
                    displayed = self.run_tool(CODESIGN, "--display", "--arch", architecture,
                                              "--entitlements", "-", "--xml", str(binary)).stdout
                    entitlements = plistlib.loads(displayed) if displayed.strip() else {}
                    key = expected.get(binary)
                    self.assertEqual(entitlements, {key: True} if key else {})
                    if key:
                        self.assertIs(entitlements[key], True)

    def copy_bundle(self):
        parent = self.root / "Build with spaces"
        parent.mkdir()
        copy = parent / self.app.name
        self.run_tool("/usr/bin/ditto", str(self.app), str(copy))
        self.verify(copy, deep=True)
        return copy

    def test_headless_self_tests_from_relocated_bundle_with_spaces(self):
        copy = self.copy_bundle()
        for executable in ("MacOS/MacControlLanes", "Helpers/lanesctl"):
            with self.subTest(executable=executable):
                result = self.run_tool(str(copy / "Contents" / executable), "--self-test")
                self.assertIs(json.loads(result.stdout).get("ok"), True, result.stdout)

    def test_invalid_candidate_does_not_invalidate_known_good_bundle(self):
        candidate = self.copy_bundle()
        pristine = self.contents / "Resources/AppIcon.icns"
        original_digest = hashlib.sha256(pristine.read_bytes()).digest()
        icon = candidate / "Contents/Resources/AppIcon.icns"
        self.assertTrue(icon.is_file() and not icon.is_symlink(), icon)
        with icon.open("ab") as resource:
            resource.write(b"synthetic unsigned modification")
        self.verify(candidate, deep=True, expected=None)
        self.verify(self.app, deep=True)
        self.assertEqual(hashlib.sha256(pristine.read_bytes()).digest(), original_digest)
