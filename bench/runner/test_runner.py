import contextlib
import copy
import io
import json
from pathlib import Path
import tempfile
import unittest

from catalog import catalog_metrics, load_frozen, normalize_catalog
from mcp_stdio import FixtureMCP
from run_bench import BASELINE_DIR, aggregate_report, compare_catalog, load_budgets, main, read_json
from scenario_format import prepare_scenario
from tokenizer import canonical_json, measure, self_test
from transcript import efficiency_gates, replay_scenario


FROZEN = {
    "desktop": (28, 68225, 15090, 14674, "d42ce8da72aa078bb8fd6fbf65bb1d7602d1c438b08472a2d2f70228668677ec"),
    "chrome": (46, 28825, 6197, 6004, "301c77132aafcc2c6771d126991882650ed3b056ba9e8d3218659be30d5a517d"),
    "unified": (74, 97039, 21282, 20674, "535bedceeaedd205afb3638ebed7461aa6c5cad6388adfff903198496f462ae9"),
}
ROOT = Path(__file__).resolve().parent
CATALOG = {"tools": [{"name": "view", "description": "Read a row.", "inputSchema": {"type": "object"}}]}
VERBOSE = "Visible row: Jordan. Name, status, preference, confirmation. " * 40
IMAGE = {"type": "image", "mimeType": "image/png", "data": "c3ludGhldGlj"}


FAKE_SERVER = '''#!/usr/bin/env python3
import json
import sys

assert sys.argv[1:2] == ["mcp"]
assert sys.argv[2:3] == ["--lane"] and sys.argv[3] in {"desktop", "chrome", "unified"}
assert sys.argv[4:7] == ["--surface", "compact", "--fixture"] and sys.argv[7]
ready = False
for line in sys.stdin:
    message = json.loads(line)
    method = message["method"]
    if method == "initialize":
        result = {"protocolVersion": "2025-11-25", "instructions": "Use this synthetic fixture."}
    elif method == "notifications/initialized":
        ready = True
        continue
    elif method == "tools/list":
        assert ready
        cursor = message["params"].get("cursor")
        name = "act" if cursor else "view"
        result = {"tools": [{"name": name, "inputSchema": {"type": "object"}}]}
        if not cursor:
            result["nextCursor"] = "second"
    elif method == "benchmark/prepareTurn":
        assert message["params"]["session"] == "agent" and message["params"]["events"] == []
        result = {"ok": True}
    elif method == "benchmark/state":
        result = {"state": {"done": True, "writes": 1}}
    elif method == "tools/call":
        result = {"content": [{"type": "text", "text": "done"}], "structuredContent": {"done": True}}
    else:
        raise AssertionError(method)
    print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
'''


def scenario():
    return {
        "version": 1, "id": "short", "fixture": "synthetic", "prompt": "Set the name.",
        "v1": {"rounds": [
            {"calls": [{"name": "inspect_ui", "result": VERBOSE}]},
            {"calls": [{"name": "set_value", "arguments": {"value": "Jordan"}, "result": VERBOSE}]},
        ], "finalState": {"done": True}},
        "v2": {"rounds": [{"calls": [{"name": "act", "result": {"structuredContent": {"done": True}}}]}]},
        "oracle": {"postconditions": [{"v1": {"path": "/done"}, "v2": {"round": 0, "call": 0, "path": "/structuredContent/done"}, "equals": True}]},
    }


def suite_scenario():
    result = {"content": [{"type": "fixture_tree", "style": "ax"}]}
    observed_result = {"content": [{"type": "text", "text": VERBOSE}]}
    document = {
        "schema_version": 1, "id": "suite", "lane": "desktop", "prompt": "Set the name.", "final": "Done.",
        "initial_state": {"nodes": [
            {"ref": "root", "role": "AXWindow", "label": "Synthetic"},
            {"repeat": 100, "node": {"ref": "row{i}", "role": "AXRow", "parentRef": "root", "label": "Name {i}"}},
        ], "backend": {"done": False, "writes": 0}},
        "events": {}, "sessions": {"agent": {}},
        "v1": [
            {"id": "t1", "session": "agent", "tool": "view", "arguments": {}, "result": result},
            {"id": "t2", "session": "agent", "tool": "act", "arguments": {}, "result": result},
        ],
        "v2": [{"id": "t1", "session": "agent", "tool": "act", "arguments": {},
                "result": {"content": [], "structuredContent": {"done": True}}}],
        "oracle": {"turns": {"v1": 2, "v2": 1},
                   "shared": [{"path": "/state/writes", "equals": 1}], "v1": [],
                   "v2": [{"path": "/turns/t1/structuredContent/done", "equals": True}]},
    }
    evidence = {"v1": {"state": {"writes": 1}, "turns": {"t1": observed_result, "t2": observed_result}}}
    return document, evidence


class BenchmarkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.frozen = read_json(BASELINE_DIR / "v1-catalog-baseline.json")
        cls.desktop = cls.frozen["catalogs"]["desktop"]["payload"]
        cls.budgets = load_budgets()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)

    def json_file(self, relative_path, data):
        path = self.directory / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(canonical_json(data), encoding="utf-8")
        return path

    def fake_lanesctl(self, source=FAKE_SERVER):
        executable = self.directory / "fake-lanesctl"
        executable.write_text(source, encoding="utf-8")
        executable.chmod(0o700)
        return str(executable)

    def test_exact_frozen_baseline_and_capture_sanitization(self):
        metrics = load_frozen(self.frozen)
        for lane, expected in FROZEN.items():
            with self.subTest(lane=lane):
                self.assertEqual(tuple(metrics[lane][field] for field in ("tools", "utf8_bytes", "o200k_base", "cl100k_base", "sha256")), expected)
        raw = canonical_json(self.frozen).lower()
        self.assertNotRegex(raw, r"nathan|dittodub|/(?:users|home)/[^/\s]+|[\w.+-]+@[\w.-]+\.[\w-]+")
        self.assertEqual(self.frozen["catalogs"]["desktop"]["source_raw_utf8_bytes"], 68223)
        self.assertEqual(self.frozen["catalogs"]["chrome"]["source_raw_utf8_bytes"], 28757)
        altered = copy.deepcopy(self.frozen)
        altered["catalogs"]["desktop"]["payload"]["tools"][0]["description"] += " extra"
        with self.assertRaisesRegex(ValueError, "fingerprint"):
            load_frozen(altered)

    def test_canonical_json_and_tokenizer_are_exact(self):
        self_test()
        forward = {"z": "你好 🌍", "a": [1, True]}
        backward = dict(reversed(tuple(forward.items())))
        self.assertEqual(canonical_json(forward), canonical_json(backward))
        self.assertEqual(measure(canonical_json(forward)), {"utf8_bytes": 32, "o200k_base": 12, "cl100k_base": 14})
        self.assertGreater(measure("<|endoftext|>")["o200k_base"], 1)

    def test_one_real_catalog_token_over_cap_fails(self):
        original = copy.deepcopy(CATALOG)
        schema = original["tools"][0]
        schema["description"] = "word"
        schema["description"] += " word" * (1200 - catalog_metrics(original)["o200k_base"])
        first = catalog_metrics(original)
        schema["description"] += " word"
        second = catalog_metrics(original)
        self.assertEqual((first["o200k_base"], second["o200k_base"]), (1200, 1201))
        desktop = load_frozen(self.frozen)["desktop"]
        self.assertTrue(compare_catalog("desktop", desktop, first, self.budgets)["passed"])
        self.assertFalse(compare_catalog("desktop", desktop, second, self.budgets)["passed"])

    def test_complete_export_normalizes_without_dropping_tool_fields(self):
        parameters = {"type": "object", "properties": {"a": {"type": "string"}}}
        definition = {"name": "sample", "description": "Résumé", "parameters": parameters, "annotations": {"readOnlyHint": True}}
        expected = {"name": "sample", "description": "Résumé", "inputSchema": parameters, "annotations": {"readOnlyHint": True}}
        self.assertEqual(normalize_catalog({"result": {"tools": [definition]}}), {"tools": [expected]})
        with self.assertRaisesRegex(ValueError, "nextCursor"):
            normalize_catalog({"tools": [definition], "nextCursor": "missing"})

    def test_mcp_reads_all_pages_and_counts_wire(self):
        with FixtureMCP(self.fake_lanesctl(), "desktop", "catalog", 2) as session:
            self.assertEqual([tool["name"] for tool in session.list_tools()["tools"]], ["act", "view"])
            diagnostics = session.catalog_diagnostics
            self.assertEqual(diagnostics["pages"], 2)
            self.assertGreater(diagnostics["wire_responses"]["utf8_bytes"], diagnostics["canonical_response_lines"]["utf8_bytes"])
            self.assertEqual(diagnostics["initialize_instructions"], measure("Use this synthetic fixture."))

    def test_mcp_fixture_eof_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "exited"):
            with FixtureMCP(self.fake_lanesctl("#!/bin/sh\nexit 0\n"), "desktop", "catalog", 2):
                self.fail("Fixture did not negotiate MCP")

    def test_task_live_result_is_used_instead_of_scripted_result(self):
        script = scenario()
        script["v2"]["rounds"][0]["calls"][0]["result"] = {"structuredContent": {"done": False}}
        row = replay_scenario(script, "desktop", self.desktop, None, self.budgets, self.fake_lanesctl())
        self.assertTrue(row["passed"])
        self.assertEqual(row["v2_source"], "live_fixture_mcp")
        self.assertEqual(row["decision_round_trip_ratio"], 2)

    def test_initialize_instructions_only_change_cold_task_count(self):
        row = replay_scenario(scenario(), "desktop", self.desktop, CATALOG, self.budgets)
        with_instructions = replay_scenario(
            scenario(), "desktop", self.desktop, CATALOG, self.budgets, candidate_instructions="Read this first.",
        )
        self.assertEqual(row["v2"]["warm"], with_instructions["v2"]["warm"])
        self.assertGreater(with_instructions["v2"]["cold"]["o200k_base"], row["v2"]["cold"]["o200k_base"])

    def test_fixture_suite_requires_and_checks_independent_state(self):
        document, evidence = suite_scenario()
        path = self.directory / "suite.json"
        unaudited = replay_scenario(prepare_scenario(document, "desktop", path), "desktop", self.desktop, CATALOG, self.budgets)
        self.assertFalse(unaudited["gates"]["v1_oracle"])
        self.assertFalse(unaudited["gates"]["v2_oracle"])
        self.assertGreater(unaudited["v1"]["warm"]["o200k_base"], 1000)
        observed = replay_scenario(prepare_scenario(document, "desktop", path, evidence), "desktop", self.desktop, None, self.budgets, self.fake_lanesctl())
        self.assertTrue(observed["passed"])
        evidence["v1"]["state"]["writes"] = 2
        wrong_state = replay_scenario(prepare_scenario(document, "desktop", path, evidence), "desktop", self.desktop, None, self.budgets, self.fake_lanesctl())
        self.assertFalse(wrong_state["gates"]["v1_oracle"])

    def test_image_payload_separate_from_text_and_duplicate_gated(self):
        script = scenario()
        first, second = script["v1"]["rounds"]
        first["calls"][0]["result"] = {"content": [{"type": "text", "text": VERBOSE}, IMAGE]}
        second["calls"][0]["result"] = {"content": [IMAGE]}
        call = script["v2"]["rounds"][0]["calls"][0]
        call["result"]["content"] = [IMAGE]
        script["oracle"]["imageChecks"] = {"v2": [{"round": 0, "call": 0, "count": 1}]}
        row = replay_scenario(script, "desktop", self.desktop, CATALOG, self.budgets)
        self.assertTrue(row["passed"])
        self.assertEqual((row["v1"]["images"], row["v1"]["duplicate_images"], row["v2"]["images"]), (2, 1, 1))
        call["result"]["content"] = [{**IMAGE, "data": "YQ=="}]
        same_text = replay_scenario(script, "desktop", self.desktop, CATALOG, self.budgets)
        self.assertEqual(row["v2"]["warm"], same_text["v2"]["warm"])
        call["result"]["content"] = [IMAGE, IMAGE]
        duplicate = replay_scenario(script, "desktop", self.desktop, CATALOG, self.budgets)
        self.assertFalse(duplicate["gates"]["image_dedup"])
        self.assertFalse(duplicate["gates"]["v2_oracle"])

    def test_recorded_baseline_checks_turns_never_invents_state(self):
        document, _ = suite_scenario()
        document["oracle"]["v1"] = [{"path": "/turns/t2/imageBlockCount", "equals": 0}]
        path = self.directory / "suite.json"
        def run():
            return replay_scenario(prepare_scenario(document, "desktop", path), "desktop", self.desktop, None, self.budgets, self.fake_lanesctl())
        row = run()
        self.assertTrue(row["gates"]["v1_oracle"])
        self.assertEqual(row["v1_source"], "recorded_baseline")
        self.assertFalse(any("independent_evidence" in c for c in row["v1"]["oracle"]))
        document["oracle"]["v1"][0]["equals"] = 1
        document["oracle"]["shared"][0]["equals"] = 2
        row = run()
        self.assertFalse(row["gates"]["v1_oracle"])
        self.assertFalse(row["gates"]["v2_oracle"])

    def test_class_thresholds_including_one_token_regression(self):
        def turn(cold, warm, decisions):
            return {"cold": {"o200k_base": cold}, "warm": {"o200k_base": warm}, "decision_round_trips": decisions}
        def gates(name, cold, warm, decisions):
            return efficiency_gates(turn(1000, 100, 2), turn(cold, warm, decisions), "o200k_base", self.budgets["classes"][name])
        for name, cold, warm, decisions, failing in (
            ("batchable", 900, 50, 1, set()), ("batchable", 900, 51, 2, {"warm_token_reduction", "decision_round_trips"}),
            ("large_lookup", 250, 100, 2, set()), ("large_lookup", 251, 101, 2, {"cold_token_reduction", "warm_token_reduction"}),
            ("safety_recovery_isolation", 250, 101, 2, set()), ("safety_recovery_isolation", 251, 101, 2, {"cold_token_reduction"}),
        ):
            with self.subTest(name=name, warm=warm, cold=cold):
                self.assertEqual({k for k, v in gates(name, cold, warm, decisions).items() if not v}, failing)

    def test_aggregate_rejects_single_token_missing_case_and_recorded_pass(self):
        def metric(value): return {"o200k_base": value}
        row = {"v1": {"cold": metric(100), "warm": metric(100)}, "v2": {"cold": metric(15), "warm": metric(20),
               "oracle": [{"passed": True}], "duplicate_images": 0}, "gates": {"live_v2_state": True}}
        tasks = {name: copy.deepcopy(row) for name in self.budgets["scenarios"]}
        catalog = {name: {"v1": metric(100), "v2": metric(10)} for name in FROZEN}
        def gate(): return aggregate_report({"catalog": catalog, "tasks": tasks}, self.budgets, True)
        self.assertTrue(gate()["passed"])
        changed = next(iter(tasks.values()))
        for temp in ("cold", "warm"): changed["v2"][temp]["o200k_base"] += 1
        catalog["chrome"]["v2"]["o200k_base"] += 1
        changed["gates"]["live_v2_state"] = False
        changed["v2"]["duplicate_images"] = 1
        self.assertEqual({k for k, v in gate()["gates"].items() if not v}, {"cold", "warm", "combined_catalog", "live_v2_oracle", "image_dedup"})
        changed["gates"]["live_v2_state"] = True
        changed["v2"]["oracle"][0]["passed"] = False
        self.assertFalse(gate()["gates"]["live_v2_oracle"])
        tasks.popitem()
        self.assertFalse(gate()["gates"]["scenario_inventory"])

    def test_all_writes_reproducible_report_and_reports_missing_scenarios(self):
        exported = self.json_file("export.json", {lane: CATALOG for lane in FROZEN})
        self.json_file("scenarios/desktop/short.json", scenario())
        browser = self.json_file("scenarios/browser/short.json", scenario())
        path = self.directory / "latest-report.json"
        options = ["--mode", "all", "--v2-catalog", str(exported), "--scenarios-dir", str(self.directory / "scenarios"), "--report", str(path)]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.assertEqual(main(options), 0)
            first = path.read_bytes()
            self.assertEqual(main(options), 0)
            self.assertEqual(path.read_bytes(), first)
            browser.unlink()
            self.assertEqual(main(options), 1)
        self.assertIn("| Catalog | Tools", output.getvalue())
        self.assertIn("| Scenario | Cold o200k", output.getvalue())
        self.assertIn("no scenario fixtures found", path.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
