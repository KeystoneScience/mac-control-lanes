import argparse
import json
import math
import os
from pathlib import Path
import re
import shutil
import tempfile

from catalog import LANES, catalog_metrics, load_frozen, normalize_catalog
from mcp_stdio import FixtureMCP
from scenario_format import prepare_scenario
from tokenizer import TOKENIZER_VERSION, self_test, within_token_cap
from transcript import meets_reduction, percent_reduction, replay_scenario


BENCH_DIR = Path(__file__).resolve().parents[1]
BASELINE_DIR = BENCH_DIR / "baseline"
SCENARIO_LANES = {"desktop": "desktop", "browser": "chrome"}
BENCH_ERRORS = (OSError, KeyError, ValueError, TypeError, AttributeError, RuntimeError)


def read_json(path):
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


def load_budgets():
    budgets = read_json(BASELINE_DIR / "budgets.json")
    if budgets["version"] != 2 or budgets["encoding"] != "o200k_base":
        raise ValueError("Unsupported benchmark budgets")
    catalog = budgets["catalog_max_tokens"]
    if any(type(catalog[lane]) is not int or catalog[lane] <= 0 for lane in LANES):
        raise ValueError("Invalid catalog budgets")
    expected = {"batchable": {"warm_percent", "decision_ratio"}, "large_lookup": {"warm_percent", "cold_percent"},
                "safety_recovery_isolation": {"cold_percent"}}
    if ({name: set(limits) for name, limits in budgets["classes"].items()} != expected or len(budgets["scenarios"]) != 10 or
            set(budgets["scenarios"].values()) != set(expected) or set(budgets["aggregate"]) != {"warm_percent", "cold_percent", "combined_catalog_percent"}):
        raise ValueError("Invalid suite budget inventory")
    for limits in [budgets["aggregate"], *budgets["classes"].values()]:
        for name, value in limits.items():
            if type(value) is not int or not (value >= 1 if name == "decision_ratio" else 0 <= value <= 100):
                raise ValueError("Invalid efficiency budget")
    return budgets


def discover_executable(option):
    if option is not None:
        if os.sep in option or Path(option).is_file():
            return str(Path(option).resolve())
        return shutil.which(option) or option
    for path in (BENCH_DIR.parent / ".build" / "debug" / "lanesctl", BENCH_DIR.parent / "out" / "dev" / "bin" / "lanesctl"):
        if os.access(path, os.X_OK) and path.is_file():
            return str(path)
    return shutil.which("lanesctl")


def candidate_catalog(args, lane, executable):
    if args.v2_catalog is not None:
        path = args.v2_catalog
        document = read_json(path / f"{lane}.json") if path.is_dir() else read_json(path)[lane]
        return normalize_catalog(document), {}, ""
    if executable is None:
        raise ValueError("No lanesctl found; specify --lanesctl or --v2-catalog")
    with FixtureMCP(executable, lane, args.fixture, args.timeout) as session:
        payload = session.list_tools()
        return payload, session.catalog_diagnostics, session.instructions


def compare_catalog(lane, v1, v2, budgets):
    limit = budgets["catalog_max_tokens"][lane]
    return {
        "v1": v1,
        "v2": v2,
        "o200k_base_max": limit,
        "o200k_base_reduction_percent": percent_reduction(v1["o200k_base"], v2["o200k_base"]),
        "passed": v2["tools"] > 0 and within_token_cap(v2, limit),
    }


def aggregate_report(report, budgets, suite):
    limits, encoding = budgets["aggregate"], budgets["encoding"]
    gates, metrics = {}, {}

    def reduction(name, counts, minimum):
        before, after = counts
        metrics[name] = {"v1": before, "v2": after, "reduction_percent": percent_reduction(before, after), "minimum_percent": minimum}
        gates[name] = meets_reduction(before, after, minimum)

    if "catalog" in report:
        catalogs = report["catalog"]
        gates["catalog_inventory"] = set(catalogs) == set(LANES)
        reduction("combined_catalog", [sum(catalogs[lane][s][encoding] for lane in ("desktop", "chrome") if lane in catalogs)
                                       for s in ("v1", "v2")], limits["combined_catalog_percent"])
    if suite and "tasks" in report:
        tasks = report["tasks"]
        gates["scenario_inventory"] = set(tasks) == set(budgets["scenarios"])
        for temp in ("warm", "cold"):
            reduction(temp, [sum(row[s][temp][encoding] for row in tasks.values()) for s in ("v1", "v2")], limits[temp + "_percent"])
        checks = [check for row in tasks.values() for check in row["v2"]["oracle"]]
        metrics["v2_oracle"] = {"passed": sum(c["passed"] for c in checks), "total": len(checks)}
        gates["live_v2_oracle"] = bool(checks) and all(c["passed"] for c in checks) and all(
            row["gates"].get("live_v2_state", False) for row in tasks.values())
        metrics["duplicate_images"] = sum(row["v2"]["duplicate_images"] for row in tasks.values())
        gates["image_dedup"] = metrics["duplicate_images"] == 0
    return {"metrics": metrics, "gates": gates, "passed": all(gates.values())}


def run(args):
    report = {
        "version": 2, "mode": args.mode, "transcript_projection": "lanes-model-text-jsonl-v1",
        "tokenizer": {"name": "tiktoken", "version": TOKENIZER_VERSION}, "errors": [],
    }
    try:
        self_test()
        frozen = read_json(BASELINE_DIR / "v1-catalog-baseline.json")
        baseline = load_frozen(frozen)
        budgets = load_budgets()
    except BENCH_ERRORS as exc:
        report["errors"].append(f"Benchmark setup: {exc}")
        return {**report, "passed": False}
    executable = discover_executable(args.lanesctl)
    candidates = {}
    instructions = {}
    suite = args.scenarios_dir.resolve() == (BENCH_DIR / "scenarios").resolve()
    if args.mode in ("catalog", "all"):
        report["catalog_source"] = "export" if args.v2_catalog is not None else "live_fixture_mcp"
        report["catalog"] = {}
        for lane in LANES:
            try:
                candidates[lane], diagnostics, instructions[lane] = candidate_catalog(args, lane, executable)
                report["catalog"][lane] = {**compare_catalog(lane, baseline[lane], catalog_metrics(candidates[lane]), budgets), **diagnostics}
            except BENCH_ERRORS as exc:
                report["errors"].append(f"Catalog {lane}: {exc}")
    if args.mode in ("tasks", "all"):
        report["tasks"] = {}
        use_live_tasks = not args.recorded_tasks and (args.lanesctl is not None or args.v2_catalog is None)
        task_executable = executable if use_live_tasks else None
        for family, lane in SCENARIO_LANES.items():
            paths = sorted((args.scenarios_dir / family).glob("*.json"))
            if not paths:
                report["errors"].append(f"Tasks {family}: no scenario fixtures found")
                continue
            if task_executable is None and lane not in candidates:
                try:
                    candidates[lane], _, instructions[lane] = candidate_catalog(args, lane, executable)
                except BENCH_ERRORS as exc:
                    report["errors"].append(f"Tasks {family}: {exc}")
                    continue
            seen = set()
            for path in paths:
                try:
                    evidence_path = (args.evidence_dir / family / path.name) if args.evidence_dir is not None else None
                    evidence = read_json(evidence_path) if evidence_path is not None and evidence_path.is_file() else None
                    scenario = prepare_scenario(read_json(path), family, path, evidence)
                    ident = scenario["id"]
                    suite |= "suiteOracle" in scenario or f"{family}/{ident}" in budgets["scenarios"]
                    if not isinstance(ident, str) or re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}", ident) is None or ident in seen:
                        raise ValueError("Invalid or duplicate scenario ID")
                    seen.add(ident)
                    report["tasks"][f"{family}/{ident}"] = replay_scenario(
                        scenario, lane, frozen["catalogs"][lane]["payload"], candidates.get(lane), budgets, task_executable, args.timeout,
                        candidate_instructions=instructions.get(lane, ""),
                    )
                except BENCH_ERRORS as exc:
                    report["errors"].append(f"Task {path.relative_to(args.scenarios_dir)}: {exc}")
    report["aggregate"] = aggregate_report(report, budgets, suite)
    if "tasks" in report:
        report["task_scope"] = "benchmark_suite" if suite else "runner_fixture_only"
    report["passed"] = not report["errors"] and report["aggregate"]["passed"] and all(
        row["passed"] for section in ("catalog", "tasks") for row in report.get(section, {}).values()
    )
    return report


def pair(before, after, key):
    return f"{before[key]:,} → {after[key]:,}"


def status(passed):
    return "PASS" if passed else "FAIL"


def markdown(report):
    lines = [f"**Token benchmark: {status(report['passed'])}**"]
    if report.get("catalog"):
        lines += [
            "", "| Catalog | Tools | UTF-8 bytes | o200k_base | cl100k_base | o200k cap | Gate |",
            "|---|---:|---:|---:|---:|---:|---|",
        ]
        for name, row in report["catalog"].items():
            before, after = row["v1"], row["v2"]
            metrics = " | ".join(pair(before, after, key) for key in ("tools", "utf8_bytes", "o200k_base", "cl100k_base"))
            lines.append(f"| {name} | {metrics} | {row['o200k_base_max']:,} | {status(row['passed'])} |")
    if report.get("tasks"):
        lines += [
            "", "| Scenario | Cold o200k | Warm o200k | Decisions | Images (duplicates) | Gate |",
            "|---|---:|---:|---:|---:|---|",
        ]
        for name, row in report["tasks"].items():
            before, after = row["v1"], row["v2"]
            cold = pair(before["cold"], after["cold"], "o200k_base")
            warm = pair(before["warm"], after["warm"], "o200k_base")
            turns = pair(before, after, "decision_round_trips")
            images = f"{before['images']} ({before['duplicate_images']}) → {after['images']} ({after['duplicate_images']})"
            failed = ", ".join(gate for gate, passed in row["gates"].items() if not passed)
            outcome = f"FAIL: {failed}" if failed else "PASS"
            lines.append(f"| {name} | {cold} | {warm} | {turns} | {images} | {outcome} |")
    if aggregate := report.get("aggregate"):
        lines.append("")
        for name, metric in aggregate["metrics"].items():
            if isinstance(metric, dict) and "reduction_percent" in metric:
                lines.append(f"- {name}: {metric['v1']:,} → {metric['v2']:,} ({metric['reduction_percent']}% reduction; minimum {metric['minimum_percent']}%)")
            elif name == "v2_oracle":
                lines.append(f"- v2 oracle: {metric['passed']}/{metric['total']} assertions passed")
            else:
                lines.append(f"- {name}: {metric}")
        failed = [gate for gate, passed in aggregate["gates"].items() if not passed]
        if failed:
            lines.append("- Failed aggregate gates: " + ", ".join(failed))
    if report["errors"]:
        lines += ["", *(f"- {error}" for error in report["errors"])]
    return "\n".join(lines)


def write_report(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(report, stream, indent=2, ensure_ascii=False, sort_keys=True, allow_nan=False)
            stream.write("\n")
            stream.flush()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Measure fixture-only catalog and transcript token budgets")
    parser.add_argument("--mode", choices=("catalog", "tasks", "all"), default="all")
    parser.add_argument("--lanesctl", help="Fixture-capable lanesctl executable")
    parser.add_argument("--fixture", default=str(BENCH_DIR / "runner" / "catalog-fixture.json"), help="lanesctl fixture path for catalog discovery")
    parser.add_argument("--v2-catalog", type=Path, help="Exported catalog bundle JSON or directory containing lane JSON files")
    parser.add_argument("--scenarios-dir", type=Path, default=BENCH_DIR / "scenarios")
    parser.add_argument("--evidence-dir", type=Path, help="Independent fixture replay observations, organized like --scenarios-dir")
    parser.add_argument("--recorded-tasks", action="store_true", help="Use recorded task projections even when lanesctl serves the catalog")
    parser.add_argument("--report", type=Path, help="Report destination (default in all mode: bench/baseline/latest-report.json)")
    parser.add_argument("--timeout", type=float, default=10, help="Seconds per fixture MCP request")
    args = parser.parse_args(argv)
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be positive and finite")
    report = run(args)
    destination = args.report or (BASELINE_DIR / "latest-report.json" if args.mode == "all" else None)
    if destination is not None:
        try:
            write_report(destination, report)
        except OSError as exc:
            report["errors"].append(f"Cannot write report: {exc}")
            report["passed"] = False
    print(markdown(report))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
