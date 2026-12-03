import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import settings
import v2_bridge as bridge


LEGACY_CONFIG = """
local_prefix = "studio"
allow_foreground = false
engine = "playwright"
[client_paths]
codex = ["~/Other/config.toml"]
[paths]
locks_dir = "~/Shared Locks"
[profiles.main]
directory = "Profile 2"
lane = "custom-browser"
summary = "Work · Local"
[profiles.personal]
directory = "Default"
[workers.batch]
viewport = "800x600"
[remotes.travel]
ssh_host = "travel-mac"
profiles = ["main"]
[remotes.travel.profile_details.main]
summary = "Remote Chrome"
"""


class BridgeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.conf = self.root / "config"
        self.conf.mkdir()
        self.data = self.root / "data"
        self.path = self.conf / "config.toml"
        self.env = {"HOME": str(self.root), "MCL_DATA_DIR": str(self.data), "MCL_CONFIG_DIR": str(self.conf)}
        self.app = self.root / "MacControlLanes.app"
        self.dev = self.root / "checkout"
        for constant, value in (("SYSTEM_APP", self.app), ("REPO", self.dev)):
            patcher = patch.object(bridge, constant, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def load(self, text, **kwargs):
        self.path.write_text(text, encoding="utf-8")
        return bridge.load_config(env=self.env, **kwargs)

    def executable(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
        path.chmod(0o700)
        return path

    def test_existing_example_and_default_policy(self):
        example = ROOT / "config.example.toml"
        original = example.read_bytes()
        old = settings.load(example)
        config = bridge.load_config(example, env=self.env)
        self.assertEqual(config, old | {"v2": bridge.V2_DEFAULTS, "vms": {}})
        self.assertEqual(settings.lanes(config), settings.lanes(old))
        self.assertEqual(original, example.read_bytes())
        for raw in ({}, {"allow_foreground": True}):
            foreground = bridge.check_parity_invariants(raw, self.env)["allow_foreground"]
            self.assertEqual(foreground["policy"], "background_first")
            self.assertEqual(foreground["defaulted"], not raw)

    def test_preserves_legacy_data_and_launcher_argv(self):
        config = self.load(LEGACY_CONFIG + 'desktop_note = "opaque"\n')
        old = settings.load(self.path)
        self.assertEqual({key: config[key] for key in old}, old)
        self.assertEqual(bridge.check_parity_invariants(config, self.env)["allow_foreground"]["policy"], "background_only")
        cases = {
            "peekaboo-studio": (["desktop"], "peekaboo.lock"),
            "custom-browser": (["chrome", "main"], "chrome-Profile-2.lock"),
            "chrome-studio-personal": (["chrome", "personal"], "chrome-Default.lock"),
            "studio-chrome-headless-batch": (["chrome", "--worker", "batch"], None),
            "chrome-studio-headless": (["chrome", "--headless"], "chrome-headless.lock"),
            "peekaboo-travel": (["remote", "travel", "desktop"], None),
            "chrome-travel-main": (["remote", "travel", "chrome", "main"], None),
        }
        self.assertEqual(list(settings.lanes(config)), list(cases))
        for lane, (args, lock) in cases.items():
            with self.subTest(lane=lane):
                plan = bridge.plan_lane_command(lane, config, self.env)
                launcher = [sys.executable, "-E", "-s", "-B", str(ROOT / "src/launch.py")]
                self.assertEqual(plan["argv"], launcher + args)
                self.assertEqual(plan["lock_path"], str(self.root / "Shared Locks" / lock) if lock else None)
        config = self.load("desktop = false\n" + LEGACY_CONFIG)
        with self.assertRaisesRegex(ValueError, "Unknown lane"):
            bridge.plan_lane_command("peekaboo-studio", config, self.env)
        self.assertEqual(bridge.plan_lane_command("peekaboo-travel", config, self.env)["argv"][-3:],
                         ["remote", "travel", "desktop"])

    def test_keeps_v1_tolerant_loading_opt_in(self):
        text = '[profiles.bad]\ndirectory = "other"\n[profiles.good]\ndirectory = "Default"\n'
        with self.assertRaisesRegex(ValueError, "profiles.bad"):
            self.load(text)
        with patch("sys.stderr") as stderr:
            self.assertEqual(list(self.load(text, strict=False)["profiles"]), ["good"])
        stderr.write.assert_called()

    def test_v2_schema_validation(self):
        for setting in ('engine = "swift"', 'surface = "tiny"', 'rollback_to_v1 = 1',
                        'app_path = "relative.app"', 'app_path = false', 'extra = true'):
            with self.subTest(setting=setting), self.assertRaisesRegex(ValueError, "v2"):
                self.load("[v2]\n" + setting)
        with self.assertRaisesRegex(ValueError, "must be a table"):
            self.load("v2 = false")

    def test_vm_defaults_and_adapters(self):
        config = self.load('[vms.guest]\n[vms.qa]\nbackend = "tart"\n[vms.lab]\nbackend = "lume"\n'
                           'transport = "ssh"\nauto_start = true\nidle_suspend_minutes = 0\nlabel = "Lab · QA"\n')
        self.assertEqual(config["vms"]["guest"], bridge.VM_DEFAULTS | {"label": "guest", "transport": "vsock"})
        self.assertEqual(config["vms"]["qa"]["transport"], "ssh")
        self.assertEqual(config["vms"]["lab"]["label"], "Lab · QA")
        self.assertIs(config["vms"]["lab"]["auto_start"], True)
        self.assertEqual(config["vms"]["lab"]["idle_suspend_minutes"], 0)
        self.assertFalse(self.data.exists())

    def test_invalid_vm_values(self):
        for setting in ('backend = "docker"', 'transport = "tcp"', 'memory_mib = 0', 'memory_mib = true',
                        'disk_gib = -5', 'disk_gib = 5.5', 'cpu_count = "4"', 'cpu_count = 0',
                        'idle_suspend_minutes = -1', 'label = 2', 'auto_start = "yes"', 'profile_path = "/tmp"',
                        'backend = "tart"\ntransport = "vsock"'):
            with self.subTest(setting=setting), self.assertRaisesRegex(ValueError, "vms.guest"):
                self.load("[vms.guest]\n" + setting)
        for text in ("vms = []", "[vms.Guest]", "[vms]\nguest = false"):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, "vms"):
                self.load(text)

    def test_collision_between_existing_names_and_vm_names(self):
        for text in (
            '[profiles.main]\ndirectory = "Default"\nlane = "vm-guest"\n[vms.guest]\n',
            '[profiles.main]\ndirectory = "Default"\nlane = "peekaboo"\n',
            '[profiles.main]\ndirectory = "Default"\nlane = "chrome-headless-batch"\n[workers.batch]\n',
        ):
            self.path.write_text(text, encoding="utf-8")
            parity = bridge.check_parity_invariants(settings.load(self.path), self.env)
            self.assertEqual(parity["lane_names"]["status"], "invalid")
            with self.assertRaisesRegex(ValueError, "Duplicate server name"):
                bridge.load_config(env=self.env)

    def test_vm_worker_path_overlap_and_symlinks_are_not_created_or_admitted(self):
        self.data.mkdir()
        workers = self.data / "workers"
        workers.mkdir()
        config = self.load("[vms.guest]\n[workers.batch]\n")
        self.assertFalse((self.data / "vms").exists())
        (self.data / "vms").symlink_to(workers, target_is_directory=True)
        self.assertEqual(bridge.check_parity_invariants(config, self.env)["profile_isolation"]["status"], "invalid")
        with self.assertRaisesRegex(ValueError, "overlaps"):
            bridge.plan_lane_command("peekaboo", config, self.env)
        (self.data / "vms").unlink()
        config["paths"] = {"workers_dir": str(self.data / "VMs" / "guest" / "working")}
        self.assertEqual(bridge.doctor_v2_checks(config, self.env)["vms"]["status"], "invalid")

    def test_application_executable_precedence_and_invalid_pin_does_not_substitute(self):
        dev = self.executable(self.dev / "out/dev/bin/lanesctl")
        self.assertEqual(bridge.resolve_lanesctl_binary({}, self.env), dev)
        system = self.executable(self.app / bridge.HELPER)
        self.assertEqual(bridge.resolve_lanesctl_binary({}, self.env), system)
        local = self.executable(self.root / "Custom App.app" / bridge.HELPER)
        config = self.load('[v2]\napp_path = "~/Custom App.app"\n')
        self.assertEqual(bridge.resolve_lanesctl_binary(config, self.env), local)
        override = self.executable(self.root / "explicit" / "lanesctl")
        self.env["MCL_LANESCTL_BIN"] = str(override)
        self.assertEqual(bridge.resolve_lanesctl_binary(config, self.env), override)
        override.chmod(0o600)
        self.assertIsNone(bridge.resolve_lanesctl_binary(config, self.env))
        override.chmod(0o722)
        self.assertIsNone(bridge.resolve_lanesctl_binary(config, self.env))
        self.env["MCL_LANESCTL_BIN"] = "./relative"
        self.assertIsNone(bridge.resolve_lanesctl_binary(config, self.env))

    def test_binary_symlinks_must_stay_inside_trusted_root(self):
        nested = self.executable(self.app / "Contents/MacOS/real-cli")
        helper = self.app / bridge.HELPER
        helper.parent.mkdir()
        helper.symlink_to(nested)
        self.assertEqual(bridge.resolve_lanesctl_binary({}, self.env), nested)
        helper.unlink()
        outside = self.executable(self.root / "outside" / "lanesctl")
        helper.symlink_to(outside)
        self.assertIsNone(bridge.resolve_lanesctl_binary({}, self.env))
        self.env["MCL_LANESCTL_BIN"] = str(helper)
        self.assertIsNone(bridge.resolve_lanesctl_binary({}, self.env))
        self.env.pop("MCL_LANESCTL_BIN")
        alias = self.root / "Alias.app"
        alias.symlink_to(self.app, target_is_directory=True)
        self.assertIsNone(bridge.resolve_lanesctl_binary({"v2": {"app_path": str(alias)}}, self.env))

    def test_native_and_compat_surface_selection_and_environment(self):
        binary = self.executable(self.app / bridge.HELPER)
        env = self.env | {"LC_ALL": "C", "PATH": "/usr/bin", "SSH_AUTH_SOCK": "/tmp/agent.sock",
                          "AGENT_CHROME_LOCK_TIMEOUT": "17", "MCL_LOCK_DIR": "/wrong-lock-root",
                          "PLAYWRIGHT_MCP_EXTENSION_TOKEN": "not-inherited", "API_KEY": "not-inherited",
                          "MCL_CLIENT_ID": "canary", "MCL_TOKEN_FILE": str(self.conf / "canary.token"),
                          "MCL_STATE_DIR": str(self.data / "state"), "LC_INVALID=KEY": "not-inherited",
                          "DYLD_INSERT_LIBRARIES": "/unsafe", "NODE_OPTIONS": "--require /unsafe",
                          "AGENT_OPEN_CMD": "/unsafe", "MCL_LANESCTL_BIN": str(binary)}
        for surface in ("compact", "compat"):
            with self.subTest(surface=surface):
                config = self.load(LEGACY_CONFIG + f'[v2]\nengine = "native"\nsurface = "{surface}"\n[vms.guest]\n')
                for lane in (*settings.lanes(config), "vm-guest"):
                    plan = bridge.plan_lane_command(lane, config, env)
                    self.assertEqual(plan["argv"], [str(binary), "mcp", "--lane", lane, "--surface", surface,
                                                   "--engine", "native"])
                    self.assertEqual(plan["env"], self.env | {
                        "LC_ALL": "C", "PATH": "/usr/bin", "SSH_AUTH_SOCK": "/tmp/agent.sock",
                        "MCL_CLIENT_ID": "canary", "MCL_TOKEN_FILE": str(self.conf / "canary.token"),
                        "MCL_STATE_DIR": str(self.data / "state"),
                        "AGENT_CHROME_LOCK_TIMEOUT": "17", "MCL_LOCK_DIR": str(self.root / "Shared Locks"),
                    })
                self.assertEqual(bridge.plan_lane_command("custom-browser", config, env)["lock_path"],
                                 str(self.root / "Shared Locks/chrome-Profile-2.lock"))
        config = self.load('[v2]\nengine = "compat"\nsurface = "compact"\n')
        plan = bridge.plan_lane_command("peekaboo", config, env)
        self.assertEqual(plan["argv"][-1], "desktop")
        self.assertEqual((plan["engine"], plan["surface"]), ("compat", "compat"))
        self.assertTrue(bridge.NATIVE_ENV.isdisjoint(plan["env"]))

    def test_rollback_flags_future_admission_only_and_missing_binary_is_v1(self):
        text = '[v2]\nengine = "native"\n[vms.guest]\n'
        config = self.load(text)
        previous = self.data / "releases/previous/src"
        previous.mkdir(parents=True)
        (previous / "launch.py").touch()
        (self.data / "current").symlink_to(previous.parent, target_is_directory=True)
        self.assertEqual(bridge.plan_lane_command("peekaboo", config, self.env)["reason"], "native_unavailable")
        binary = self.executable(self.app / bridge.HELPER)
        before = bridge.plan_lane_command("peekaboo", config, self.env)
        marker = self.conf / bridge.ROLLBACK_MARKER
        marker.mkdir(mode=0o700)
        with patch.object(bridge, "resolve_lanesctl_binary", side_effect=AssertionError("must not resolve")):
            after = bridge.plan_lane_command("peekaboo", config, self.env)
        self.assertEqual(before["argv"][0], str(binary))
        self.assertEqual(after["argv"][-2:], [str(previous / "launch.py"), "desktop"])
        self.assertEqual(after["reason"], "marker")
        self.assertEqual(self.path.read_text(encoding="utf-8"), text)
        self.assertFalse((self.conf / "locks").exists())
        with self.assertRaisesRegex(ValueError, "no v1 fallback"):
            bridge.plan_lane_command("vm-guest", config, self.env)
        marker.rmdir()
        explicit = self.load('[v2]\nengine = "native"\nrollback_to_v1 = true\n')
        self.assertEqual(bridge.plan_lane_command("peekaboo", explicit, self.env)["reason"], "config")
        self.assertEqual(bridge.check_parity_invariants(explicit, self.env)["rollback"]["source"], "config")

    def test_doctor_is_passive_structured_and_checks_exact_origin(self):
        config = self.load('desktop = false\n[profiles.main]\ndirectory = "Default"\n[vms.guest]\n')
        binary = self.executable(self.app / bridge.HELPER)
        (self.app / "Contents/Info.plist").touch()
        self.data.mkdir()
        node = self.executable(self.data / "node")
        (self.data / "runtime.json").write_text(json.dumps({"node": str(node)}), encoding="utf-8")
        entry = self.data / "deps/node_modules/patchright-core/lib/entry/mcp.js"
        entry.parent.mkdir(parents=True)
        entry.touch()
        launcher = self.executable(self.data / "bin/agent-tab-group-host")
        chrome = self.root / "Library/Application Support/Google/Chrome"
        host = chrome / f"NativeMessagingHosts/{settings.TAB_GROUP_HOST_NAME}.json"
        host.parent.mkdir(parents=True)
        prefs = chrome / "Default/Preferences"
        prefs.parent.mkdir()
        extension_id = "pgphdhhfjbhnejoolakoajndccakmdbe"
        prefs.write_text(json.dumps({"extensions": {"settings": {extension_id: {}}}}), encoding="utf-8")
        manifest = {"name": settings.TAB_GROUP_HOST_NAME, "path": str(launcher), "type": "stdio",
                    "allowed_origins": [f"chrome-extension://{extension_id}/"]}
        host.write_text(json.dumps(manifest), encoding="utf-8")
        with (patch("subprocess.Popen", side_effect=AssertionError("would launch a process")),
              patch("socket.create_connection", side_effect=AssertionError("would connect"))):
            checks = bridge.doctor_v2_checks(config, self.env)
        self.assertEqual(checks["app"]["status"], "present")
        self.assertEqual(checks["binary_self_test"], {"status": "ready", "executed": False,
                                                      "argv": [str(binary), "--self-test"]})
        self.assertEqual(checks["vms"]["status"], "ok")
        self.assertEqual(checks["tab_groups"], {"status": "optional", "native_host": "present",
                                               "extension_id": extension_id, "profiles": {"main": "present"}})
        self.assertEqual(checks["rollback"]["status"], "ready")
        self.assertFalse((self.data / "vms").exists())
        manifest["allowed_origins"].append("chrome-extension://different/")
        host.write_text(json.dumps(manifest), encoding="utf-8")
        entry.unlink()
        with patch.object(bridge.doctor, "_tab_group_extension_present", return_value=None):
            degraded = bridge.doctor_v2_checks(config, self.env)
        self.assertEqual(degraded["tab_groups"]["native_host"], "mismatch")
        self.assertEqual(degraded["tab_groups"]["profiles"], {"main": "unchecked"})
        self.assertEqual(degraded["rollback"]["missing"], ["Patchright runtime"])
