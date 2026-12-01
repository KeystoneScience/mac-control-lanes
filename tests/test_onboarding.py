import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import settings


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SRC / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


detect_profiles = _load("detect_profiles", "detect-profiles.py")
bootstrap_chrome = _load("bootstrap_chrome", "bootstrap-chrome.py")
save_chrome_token = _load("save_chrome_token", "save-chrome-token.py")
install_mod = _load("install_mod", "install.py")


class OnboardingTest(unittest.TestCase):
    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()

    def _write_fake_local_state(self):
        local_state = self.home / "Local State"
        fixture = {
            "profile": {
                "info_cache": {
                    "Profile 2": {
                        "name": "Acme Work",
                        "user_name": "alex@acme.example",
                    },
                    "Default": {
                        "name": "Person 1",
                        "user_name": "alex.home@example.org",
                    },
                    "Profile 10": {
                        "name": "Acme Work",
                        "user_name": "",
                    },
                    "Profile 3": {
                        "name": "Temp Guest",
                        "user_name": "",
                        "is_ephemeral": True,
                    },
                    "System Profile": {
                        "name": "System",
                        "user_name": "",
                    },
                }
            }
        }
        local_state.write_text(json.dumps(fixture), encoding="utf-8")
        return local_state

    def test_detect_profiles_parses_local_state_and_dry_run_is_read_only(self):
        local_state = self._write_fake_local_state()
        detected = detect_profiles.detect_profiles(local_state)
        self.assertEqual([p["directory"] for p in detected], ["Default", "Profile 2", "Profile 10"])
        self.assertEqual(detected[0]["id"], "alex-home")
        self.assertEqual(detected[0]["label"], "Person 1")
        self.assertEqual(detected[0]["account"], "alex.home@example.org")
        self.assertEqual(detected[1]["id"], "acme-work")
        self.assertEqual(detected[1]["account"], "alex@acme.example")
        self.assertEqual(detected[2]["id"], "acme-work-2")
        self.assertEqual(detected[2]["account"], "")
        for p in detected:
            self.assertTrue(p["use"])
            self.assertRegex(p["id"], r"^[a-z][a-z0-9-]{0,31}$")

        config_path = self.home / "config.toml"
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(["--dry-run", "--config", str(config_path), "--local-state", str(local_state)])
        self.assertEqual(rc, 0)
        self.assertFalse(config_path.exists())
        self.assertIn("[profiles.alex-home]", buf.getvalue())
        self.assertIn("[profiles.acme-work]", buf.getvalue())
        self.assertIn("dry run", buf.getvalue().lower())

        # Write with --yes and verify settings.load() validates the generated config.
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(["--yes", "--config", str(config_path), "--local-state", str(local_state)])
        self.assertEqual(rc, 0)
        self.assertTrue(config_path.is_file())
        self.assertEqual(stat.S_IMODE(config_path.stat().st_mode), 0o600)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"alex-home", "acme-work", "acme-work-2"})

        # Re-running against existing config preserves existing entries and adds nothing.
        before = config_path.read_bytes()
        added, wrote = detect_profiles.write_detected_profiles(config_path, local_state)
        self.assertEqual(added, [])
        self.assertFalse(wrote)
        self.assertEqual(config_path.read_bytes(), before)

    def test_detect_profiles_preserves_existing_custom_profile(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'repo = "TheMakerOfWorlds/mac-control-lanes"\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n'
            'label = "My Custom Main"\n'
            'use = "Custom hint"\n',
            encoding="utf-8",
        )
        added, wrote = detect_profiles.write_detected_profiles(config_path, local_state)
        self.assertTrue(wrote)
        self.assertEqual([p["directory"] for p in added], ["Profile 2", "Profile 10"])
        cfg = settings.load(config_path)
        self.assertEqual(cfg["profiles"]["primary"]["label"], "My Custom Main")
        self.assertEqual(cfg["profiles"]["primary"]["use"], "Custom hint")
        self.assertIn("acme-work", cfg["profiles"])

    def test_extension_token_validation(self):
        valid_key = "A" * 20 + "b" * 10 + "0" * 10 + "_-z"
        self.assertEqual(len(valid_key), 43)
        self.assertEqual(bootstrap_chrome.parse_extension_token(valid_key), valid_key)
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}\n"),
            valid_key,
        )
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f'PLAYWRIGHT_MCP_EXTENSION_TOKEN="{valid_key}"'),
            valid_key,
        )
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}".encode()),
            valid_key,
        )
        self.assertEqual(save_chrome_token.normalize_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}"), valid_key)

        for bad in ("", "too-short", "A" * 42, "A" * 44, "A" * 42 + "!", "PLAYWRIGHT_MCP_EXTENSION_TOKEN=short", None):
            self.assertIsNone(bootstrap_chrome.parse_extension_token(bad))

    def test_clipboard_guard_backs_up_clears_and_restores_on_error(self):
        state = {"clip": b"original user clipboard"}

        def read_fn():
            return state["clip"]

        def write_fn(data):
            state["clip"] = data

        with bootstrap_chrome.ClipboardGuard(read_fn=read_fn, write_fn=write_fn) as guard:
            self.assertEqual(guard.read(), b"")
            write_fn(b"temporary token")
            self.assertEqual(guard.read(), b"temporary token")
        self.assertEqual(state["clip"], b"original user clipboard")

        with self.assertRaises(RuntimeError):
            with bootstrap_chrome.ClipboardGuard(read_fn=read_fn, write_fn=write_fn):
                write_fn(b"other secret")
                raise RuntimeError("boom")
        self.assertEqual(state["clip"], b"original user clipboard")

    def test_bootstrap_profile_mocked_success_skip_and_fallback(self):
        chrome_dir = self.home / "Chrome"
        tokens_dir = self.home / "tokens"
        tokens_dir.mkdir(mode=0o700)
        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "tokens_dir": tokens_dir}
        fake_key = "Z" * 43
        commands = []
        state = {"stage": "store", "token_ready": False}

        def fake_runner(cmd, **kwargs):
            commands.append(cmd)
            if "click" in cmd:
                if state["stage"] == "store":
                    state["stage"] = "confirm"
                else:
                    manifest = (
                        chrome_dir / "Profile 1" / "Extensions" / bootstrap_chrome.EXT_ID / "0.6.0_0" / "manifest.json"
                    )
                    manifest.parent.mkdir(parents=True, exist_ok=True)
                    manifest.write_text("{}", encoding="utf-8")
            if bootstrap_chrome.MANAGE_URL in cmd:
                state["token_ready"] = True
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        def fake_read_token(_profile_dir):
            return fake_key if state["token_ready"] else None

        profile = {"directory": "Profile 1", "label": "Work"}
        buf = io.StringIO()
        with redirect_stdout(buf):
            status = bootstrap_chrome.bootstrap_profile(
                "work",
                profile,
                paths,
                chrome_dir=chrome_dir,
                runner=fake_runner,
                sleep_fn=lambda _: None,
                read_token_fn=fake_read_token,
            )
        self.assertEqual(status, "ok")
        # Key is saved mode 0600 and never printed.
        token_file = tokens_dir / "Profile 1"
        self.assertTrue(token_file.is_file())
        self.assertEqual(stat.S_IMODE(token_file.stat().st_mode), 0o600)
        self.assertEqual(token_file.read_text(), fake_key)
        self.assertNotIn(fake_key, buf.getvalue())
        # Opened 2 tabs (Web Store + manage.html); never sends a blind cmd+w, reports them instead.
        self.assertFalse(any("cmd+w" in c for c in commands))
        self.assertIn("Left open", buf.getvalue())

        # Second run skips because extension and token already exist.
        commands.clear()
        buf = io.StringIO()
        with redirect_stdout(buf):
            status2 = bootstrap_chrome.bootstrap_profile(
                "work",
                profile,
                paths,
                chrome_dir=chrome_dir,
                runner=fake_runner,
                sleep_fn=lambda _: None,
                read_token_fn=fake_read_token,
            )
        self.assertEqual(status2, "skipped")
        self.assertEqual(commands, [])

        # Failure on the Add to Chrome click triggers fallback naming the failed step and still closes tabs.
        fallback_calls = []

        def failing_runner(cmd, **kwargs):
            commands.append(cmd)
            if "click" in cmd:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="click failed")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        status3 = bootstrap_chrome.bootstrap_profile(
            "other",
            {"directory": "Profile 2", "label": "Other"},
            paths,
            chrome_dir=chrome_dir,
            runner=failing_runner,
            sleep_fn=lambda _: None,
            fallback_fn=lambda k, p, step, detail: fallback_calls.append((k, step, detail)),
            read_token_fn=lambda _: None,
        )
        self.assertEqual(status3, "fallback")
        self.assertEqual(fallback_calls, [("other", "click-add-to-chrome", "click failed")])
        self.assertFalse(any("cmd+w" in c for c in commands))

    def test_ensure_peekaboo_permissions_deeplinks_and_polls(self):
        calls = []
        responses = iter(
            [
                json.dumps(
                    {
                        "success": True,
                        "data": {
                            "permissions": [
                                {"name": "Accessibility", "isGranted": False},
                                {"name": "Screen Recording", "isGranted": False},
                            ]
                        },
                    }
                ),
                json.dumps(
                    {
                        "success": True,
                        "data": {
                            "permissions": [
                                {"name": "Accessibility", "isGranted": True},
                                {"name": "Screen Recording", "isGranted": True},
                            ]
                        },
                    }
                ),
            ]
        )

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if "permissions" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout=next(responses), stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "peekaboo_app": Path("/fake/Peekaboo.app")}
        with patch.object(install_mod, "HOME", self.home):
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod.ensure_peekaboo_permissions(paths, runner=fake_runner, sleep_fn=lambda _: None)

        self.assertTrue(any(install_mod.ACCESSIBILITY_PANE in c for c in calls))
        self.assertTrue(any(install_mod.SCREEN_RECORDING_PANE in c for c in calls))
        self.assertTrue(any(c[:3] == ["/usr/bin/open", "-g", "-a"] for c in calls))
        self.assertIn("Grant Peekaboo Accessibility and Screen Recording", buf.getvalue())

    def test_ensure_peekaboo_permissions_no_wait_returns_false_without_polling(self):
        calls = []

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if "permissions" in cmd:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps(
                        {
                            "success": True,
                            "data": {
                                "permissions": [
                                    {"name": "Accessibility", "isGranted": True},
                                    {"name": "Screen Recording", "isGranted": False},
                                ]
                            },
                        }
                    ),
                    stderr="",
                )
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "peekaboo_app": Path("/fake/Peekaboo.app")}
        with patch.object(install_mod, "HOME", self.home):
            buf = io.StringIO()
            with redirect_stdout(buf):
                ok = install_mod.ensure_peekaboo_permissions(paths, runner=fake_runner, sleep_fn=lambda _: None, wait=False)

        self.assertFalse(ok)
        self.assertFalse(any(install_mod.ACCESSIBILITY_PANE in c for c in calls))
        self.assertTrue(any(install_mod.SCREEN_RECORDING_PANE in c for c in calls))
        self.assertIn("WAIT", buf.getvalue())
        self.assertIn("Screen Recording", buf.getvalue())

    def test_detect_profiles_noninteractive_use_id_and_skip_flags(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(
                [
                    "--yes",
                    "--config",
                    str(config_path),
                    "--local-state",
                    str(local_state),
                    "--id",
                    "Default=personal",
                    "--use",
                    "Default=Personal shopping, email",
                    "--id",
                    "Profile 2=work",
                    "--use",
                    "work=Acme work email and docs",
                    "--skip",
                    "Profile 10",
                ]
            )
        self.assertEqual(rc, 0)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"personal", "work"})
        self.assertEqual(cfg["profiles"]["personal"]["directory"], "Default")
        self.assertEqual(cfg["profiles"]["personal"]["use"], "Personal shopping, email")
        self.assertEqual(cfg["profiles"]["work"]["directory"], "Profile 2")
        self.assertEqual(cfg["profiles"]["work"]["use"], "Acme work email and docs")

        # Invalid format, unknown profile, invalid ID, and duplicate ID all raise ValueError.
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--use", "missing-equals"])
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--use", "Profile 99=Nope"])
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--id", "Default=Bad_ID"])
        with self.assertRaises(ValueError):
            detect_profiles.main(
                ["--dry-run", "--local-state", str(local_state), "--id", "Default=same", "--id", "Profile 2=same"]
            )
        # Explicit ID colliding with an existing profile in config.toml raises ValueError.
        with self.assertRaises(ValueError):
            detect_profiles.main(
                [
                    "--dry-run",
                    "--config",
                    str(config_path),
                    "--local-state",
                    str(local_state),
                    "--id",
                    "Profile 10=personal",
                ]
            )

    def test_bootstrap_peekaboo_cmd_places_bridge_socket_after_leaf_command(self):
        sock = self.home / "Library/Application Support/Peekaboo/bridge.sock"
        sock.parent.mkdir(parents=True, exist_ok=True)
        paths = {"peekaboo_cli": Path("/fake/peekaboo")}
        with patch.object(bootstrap_chrome, "HOME", self.home), patch.object(bootstrap_chrome, "peekaboo_bridge_running", return_value=True):
            click_cmd = bootstrap_chrome._peekaboo_cmd(
                paths, "click", "Add to Chrome", "--app", "Google Chrome", "--foreground", "--wait-for", "10s"
            )
            press_cmd = bootstrap_chrome._peekaboo_cmd(
                paths, "press", "cmd+w", "--app", "Google Chrome", "--foreground"
            )
        self.assertEqual(click_cmd[:2], ["/fake/peekaboo", "click"])
        self.assertEqual(click_cmd[-2:], ["--bridge-socket", str(sock)])
        self.assertEqual(press_cmd[:2], ["/fake/peekaboo", "press"])
        self.assertEqual(press_cmd[-2:], ["--bridge-socket", str(sock)])

    def test_prompt_detect_profiles_noninteractive_auto_merges_and_respects_opt_out(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'repo = "TheMakerOfWorlds/mac-control-lanes"\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n'
            'label = "My Custom Main"\n'
            'use = "Custom hint"\n',
            encoding="utf-8",
        )
        fake_stdin = io.StringIO("")
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", fake_stdin),
        ):
            # Opt-out leaves config untouched.
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=False)
            cfg_before = settings.load(config_path)
            self.assertEqual(set(cfg_before["profiles"].keys()), {"primary"})

            # Default non-interactive path additively merges new profiles without overwriting existing ones.
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
            cfg_after = settings.load(config_path)
            self.assertEqual(set(cfg_after["profiles"].keys()), {"primary", "acme-work", "acme-work-2"})
            self.assertEqual(cfg_after["profiles"]["primary"]["label"], "My Custom Main")
            self.assertEqual(cfg_after["profiles"]["primary"]["use"], "Custom hint")
            self.assertEqual(stat.S_IMODE(config_path.stat().st_mode), 0o600)

    def test_prompt_detect_profiles_honors_skip_profiles(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'skip_profiles = ["acme-work-2"]\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n',
            encoding="utf-8",
        )
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", io.StringIO("")),
            redirect_stdout(io.StringIO()),
        ):
            install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"primary", "acme-work"})
        self.assertEqual(cfg["skip_profiles"], ["acme-work-2"])

    def test_ensure_helper_accessibility_opens_pane_polls_and_times_out_nonfatally(self):
        calls = []
        statuses = iter([{"ok": True, "trusted": False}, {"ok": True, "trusted": True}])

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        buf = io.StringIO()
        with redirect_stdout(buf):
            ok = install_mod.ensure_helper_accessibility(
                Path("/fake/Lanes Helper.app"),
                runner=fake_runner,
                status_fn=lambda: next(statuses),
                sleep_fn=lambda _: None,
                poll_interval=0.01,
                timeout=5.0,
            )
        self.assertTrue(ok)
        self.assertIn(["/usr/bin/open", install_mod.ACCESSIBILITY_PANE], calls)
        self.assertIn("Accessibility granted", buf.getvalue())

        # Timeout continues non-fatally and returns False.
        calls.clear()
        buf = io.StringIO()
        with redirect_stdout(buf):
            ok2 = install_mod.ensure_helper_accessibility(
                Path("/fake/Lanes Helper.app"),
                runner=fake_runner,
                status_fn=lambda: {"ok": True, "trusted": False},
                sleep_fn=lambda _: None,
                poll_interval=0.01,
                timeout=0.0,
            )
        self.assertFalse(ok2)
        self.assertIn(["/usr/bin/open", install_mod.ACCESSIBILITY_PANE], calls)
        self.assertIn("WARN", buf.getvalue())

    def test_detect_profiles_skip_is_persisted_and_ids_resolve_against_originals(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        with redirect_stdout(io.StringIO()):
            rc = detect_profiles.main(
                ["--yes", "--config", str(config_path), "--local-state", str(local_state),
                 "--skip", "Profile 10"]
            )
        self.assertEqual(rc, 0)
        cfg = settings.load(config_path)
        self.assertEqual(cfg["skip_profiles"], ["Profile 10"])
        dirs = {row["directory"] for row in cfg["profiles"].values()}
        self.assertNotIn("Profile 10", dirs)
        # The installer's non-interactive merge honours the saved exclusions.
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", io.StringIO("")),
            redirect_stdout(io.StringIO()),
        ):
            install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
        dirs = {row["directory"] for row in settings.load(config_path)["profiles"].values()}
        self.assertNotIn("Profile 10", dirs)

        detected = [
            {"id": "alpha", "directory": "Default", "label": "A"},
            {"id": "beta", "directory": "Profile 1", "label": "B"},
        ]
        out = detect_profiles.apply_overrides(detected, id_map={"alpha": "beta", "beta": "gamma"})
        self.assertEqual({p["directory"]: p["id"] for p in out}, {"Default": "beta", "Profile 1": "gamma"})

    def test_bootstrap_skips_skip_profiles_and_refreshes_rotated_token(self):
        chrome_dir = self.home / "Chrome"
        manifest = chrome_dir / "Profile 1" / "Extensions" / bootstrap_chrome.EXT_ID / "0.6.0_0" / "manifest.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text("{}", encoding="utf-8")
        tokens_dir = self.home / "tokens"
        tokens_dir.mkdir(mode=0o700)
        token_path = tokens_dir / "Profile 1"
        token_path.write_text("A" * 43)
        token_path.chmod(0o600)
        self.assertTrue(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: "A" * 43))
        self.assertFalse(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: "B" * 43))
        self.assertTrue(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: None))
        # Rotated token: bootstrap rewrites the saved file without clicks.
        with redirect_stdout(io.StringIO()):
            status = bootstrap_chrome.bootstrap_profile(
                "work", {"directory": "Profile 1"}, {"peekaboo_cli": Path("/fake"), "tokens_dir": tokens_dir},
                chrome_dir=chrome_dir, runner=lambda *a, **k: self.fail("no commands expected"),
                sleep_fn=lambda _: None, read_token_fn=lambda _: "B" * 43,
            )
        self.assertEqual(status, "ok")
        self.assertEqual(token_path.read_text(), "B" * 43)
        cfg = {"profiles": {"work": {"directory": "Profile 1"}}, "skip_profiles": ["Profile 1"]}
        with patch.object(bootstrap_chrome, "resolved_paths", return_value={"tokens_dir": tokens_dir}), redirect_stdout(io.StringIO()) as out:
            self.assertEqual(bootstrap_chrome.bootstrap_all(cfg, chrome_dir=chrome_dir), 0)
        self.assertIn("All configured", out.getvalue())

    def test_chrome_app_target_prefers_default_user_data_dir(self):
        chrome_dir = Path("/Users/x/Library/Application Support/Google/Chrome")
        ps_out = (
            "  11 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome --user-data-dir=/tmp/other --profile-directory=Profile 1\n"
            "  12 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper --type=renderer\n"
            "  13 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome\n"
        )
        runner = lambda *a, **k: subprocess.CompletedProcess(a[0], 0, stdout=ps_out, stderr="")
        self.assertEqual(bootstrap_chrome._chrome_app_target(chrome_dir, runner=runner), "PID:13")


if __name__ == "__main__":
    unittest.main()
