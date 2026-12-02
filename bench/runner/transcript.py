import base64
import hashlib
import re

from catalog import catalog_metrics
from mcp_stdio import FixtureMCP
from tokenizer import ENCODINGS, canonical_json, measure, within_token_cap


METRICS = ("utf8_bytes", *ENCODINGS)
MISSING = object()


def total(*measurements):
    return {key: sum(measurement[key] for measurement in measurements) for key in METRICS}


def image_digest(block, live):
    if "data" not in block and not live:
        digest = block.get("sha256")
        if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise ValueError("Recorded image block needs data or a lowercase SHA-256")
        return digest
    data = block.get("data")
    if not isinstance(data, str) or not data:
        raise ValueError("MCP image block is missing data")
    try:
        image = base64.b64decode(data, validate=True)
    except ValueError as exc:
        raise ValueError("MCP image block is not valid base64") from exc
    return hashlib.sha256(image).hexdigest()


def visible_result(result, live):
    if isinstance(result, str):
        return result, []
    images = []
    if isinstance(result, dict) and isinstance(result.get("content"), list):
        content = []
        for block in result["content"]:
            if isinstance(block, dict) and block.get("type") == "image":
                images.append(image_digest(block, live))
                metadata = {key: value for key, value in block.items() if key not in {"data", "sha256", "type", "mimeType"}}
                if metadata:
                    content.append({"type": "image", **metadata})
            else:
                content.append(block)
        result = {**result, "content": content}
    return result, images


def read_pointer(value, pointer):
    if not isinstance(pointer, str) or (pointer and not pointer.startswith("/")) or re.search(r"~(?![01])", pointer):
        raise ValueError("Oracle path must be a JSON Pointer")
    for segment in pointer.split("/")[1:]:
        key = segment.replace("~1", "/").replace("~0", "~")
        if isinstance(value, dict):
            value = value.get(key, MISSING)
        elif isinstance(value, list) and re.fullmatch(r"0|[1-9][0-9]*", key) and int(key) < len(value):
            value = value[int(key)]
        else:
            return MISSING
    return value


def lookup_call(rounds, source):
    round_index = source.get("round")
    call_index = source.get("call")
    if type(round_index) is not int or type(call_index) is not int or min(round_index, call_index) < 0:
        raise ValueError("Oracle call requires nonnegative round and call indexes")
    try:
        return rounds[round_index][call_index]
    except IndexError as exc:
        raise ValueError("Oracle call index out of range") from exc


def oracle_checks(oracle, surface, final_state, results, image_counts, live):
    conditions = oracle["postconditions"]
    if not isinstance(conditions, list) or not conditions:
        raise ValueError("Scenario requires independent oracle postconditions")
    checks = []
    for index, condition in enumerate(conditions):
        source = condition.get(surface, {"path": condition.get("path", "")})
        if "round" in source or "call" in source:
            value = lookup_call(results, source)
        elif live or final_state is MISSING:
            raise ValueError(f"Oracle postcondition {index + 1} needs observed {surface} evidence")
        else:
            value = final_state
        observed = read_pointer(value, source.get("path", ""))
        if ("equals" in condition) == ("exists" in condition):
            raise ValueError("Oracle postcondition requires exactly one of equals or exists")
        if "equals" in condition:
            passed = observed is not MISSING and canonical_json(observed) == canonical_json(condition["equals"])
        else:
            if type(condition["exists"]) is not bool:
                raise ValueError("Oracle exists must be boolean")
            passed = (observed is not MISSING) == condition["exists"]
        checks.append({"postcondition": index + 1, "passed": passed})
    for index, condition in enumerate(oracle.get("imageChecks", {}).get(surface, [])):
        expected_count = condition["count"]
        if type(expected_count) is not int or expected_count < 0:
            raise ValueError("Oracle image count must be a nonnegative integer")
        checks.append({"image_check": index + 1, "passed": lookup_call(image_counts, condition) == expected_count})
    return checks


def suite_oracle_checks(oracle, surface, projection, results, image_counts, session):
    checks = [{"turn_count": True, "passed": len(results) == oracle["turns"][surface]}]
    if session is not None:
        state = session.request("benchmark/state", {})
        if not isinstance(state, dict) or not isinstance(state.get("state"), dict):
            raise ValueError("Fixture benchmark/state omitted observed backing state")
        state = state["state"]
    else:
        state = projection.get("observedState", MISSING)
    recorded_baseline = surface == "v1" and state is MISSING
    conditions = oracle["shared"] + oracle[surface]
    if recorded_baseline:
        checks.append({"recorded_turn_evidence": True, "passed": any(c["path"].startswith("/turns/") for c in conditions)})
    else:
        checks.append({"independent_evidence": True, "passed": state is not MISSING and any(
            c["path"].startswith("/state/") for c in conditions)})
    turns = {}
    for index, decision in enumerate(projection["rounds"]):
        ident = decision["calls"][0]["fixtureTurn"]["id"]
        result = results[index][0]
        if not isinstance(result, dict):
            raise ValueError("Scenario turn must materialize an MCP result object")
        turns[ident] = {**result, "imageBlockCount": image_counts[index][0]}
    facts = {"state": state, "turns": turns}
    for index, condition in enumerate(conditions):
        if recorded_baseline and condition["path"].startswith("/state/"):
            continue
        observed = read_pointer(facts, condition["path"])
        passed = observed is not MISSING and canonical_json(observed) == canonical_json(condition["equals"])
        checks.append({"postcondition": index + 1, "passed": passed})
    return checks


def measure_transcript(scenario, surface, catalog_payload, session=None, instructions=""):
    projection = scenario[surface]
    rounds = projection["rounds"]
    if not isinstance(rounds, list) or not rounds:
        raise ValueError("Transcript requires at least one decision round")
    inputs, outputs, images, results, image_counts = [], [], [], [], []
    startup = projection.get("startup", [])
    if not isinstance(startup, list) or not all(isinstance(block, str) for block in startup):
        raise ValueError("Model-visible startup blocks must be strings")
    messages = []

    def add(role, value, side):
        if role not in ("tool_call", "tool_result"):
            if not isinstance(value, str):
                raise ValueError("Model-visible messages must be strings")
            if not value:
                return
        messages.append(canonical_json([role, value]))
        side.append(measure(value if isinstance(value, str) else canonical_json(value)))

    add("user", scenario.get("prompt", ""), inputs)
    for decision in rounds:
        calls = decision["calls"]
        if not isinstance(calls, list) or not calls:
            raise ValueError("Decision round requires at least one tool call")
        add("assistant", decision.get("assistantText", ""), outputs)
        results.append([])
        image_counts.append([])
        for call in calls:
            name = call["name"]
            arguments = call.get("arguments", {})
            if not isinstance(name, str) or not name or not isinstance(arguments, dict):
                raise ValueError("Invalid transcript tool call")
            params = {"name": name, "arguments": arguments}
            add("tool_call", params, outputs)
            if session is not None and "fixtureTurn" in call:
                prepared = session.request("benchmark/prepareTurn", call["fixtureTurn"])
                if not isinstance(prepared, dict) or prepared.get("ok") is not True:
                    raise ValueError("Stateful fixture did not acknowledge session and events")
            result = session.request("tools/call", params) if session is not None else call["result"]
            results[-1].append(result)
            text, emitted = visible_result(result, session is not None)
            add("tool_result", text, inputs)
            images.extend(emitted)
            image_counts[-1].append(len(emitted))
    add("assistant", projection.get("finalText", ""), outputs)
    if "suiteOracle" in scenario:
        checks = suite_oracle_checks(scenario["suiteOracle"], surface, projection, results, image_counts, session)
    else:
        checks = oracle_checks(scenario["oracle"], surface, projection.get("finalState", MISSING), results, image_counts, session is not None)
    input_metrics = total(*inputs)
    output_metrics = total(*outputs)
    initialization = session.instructions if session is not None else instructions
    if initialization:
        startup = [initialization, *startup]
    warm_text = "\n".join(messages) + "\n"
    cold_prefix = "\n".join([
        canonical_json(["catalog", catalog_payload]),
        *(canonical_json(["instructions", block]) for block in startup),
    ]) + "\n"
    return {
        "cold": measure(cold_prefix + warm_text),
        "warm": measure(warm_text),
        "warm_input": input_metrics,
        "warm_output": output_metrics,
        "catalog": catalog_metrics(catalog_payload),
        "decision_round_trips": len(rounds),
        "tool_calls": sum(map(len, results)),
        "images": len(images),
        "duplicate_images": len(images) - len(set(images)),
        "oracle": checks,
    }


def percent_reduction(before, after):
    return round(100 * (before - after) / before, 4) if before else None


def meets_reduction(before, after, minimum):
    return before > 0 and (before - after) * 100 >= minimum * before


def efficiency_gates(v1, v2, encoding, limits):
    gates = {}
    for temp in ("cold", "warm"):
        if temp + "_percent" in limits:
            gates[temp + "_token_reduction"] = meets_reduction(v1[temp][encoding], v2[temp][encoding], limits[temp + "_percent"])
    if "decision_ratio" in limits:
        gates["decision_round_trips"] = v1["decision_round_trips"] >= limits["decision_ratio"] * v2["decision_round_trips"]
    return gates


def replay_scenario(scenario, lane, baseline_payload, candidate_payload, budgets, executable=None, timeout=10, candidate_instructions=""):
    if scenario["version"] != 1:
        raise ValueError("Unsupported scenario version")
    v1 = measure_transcript(scenario, "v1", baseline_payload)
    if executable is not None:
        with FixtureMCP(executable, lane, scenario["fixture"], timeout) as session:
            v2 = measure_transcript(scenario, "v2", session.list_tools(), session)
    else:
        v2 = measure_transcript(scenario, "v2", candidate_payload, instructions=candidate_instructions)
    candidate = v2["catalog"]
    encoding = budgets["encoding"]
    family = "browser" if lane == "chrome" else lane
    classification = budgets["scenarios"].get(f"{family}/{scenario['id']}")
    limits = budgets["classes"][classification] if classification else {"cold_percent": 50, "warm_percent": 50, "decision_ratio": 2}
    live_state = executable is not None and any(c.get("independent_evidence") and c["passed"] for c in v2["oracle"])
    reductions = {temperature: percent_reduction(v1[temperature][encoding], v2[temperature][encoding]) for temperature in ("cold", "warm")}
    gates = {
        "v1_oracle": all(check["passed"] for check in v1["oracle"]),
        "v2_oracle": all(check["passed"] for check in v2["oracle"]),
        "catalog": 0 < candidate["tools"] and within_token_cap(candidate, budgets["catalog_max_tokens"][lane]),
        **efficiency_gates(v1, v2, encoding, limits),
        "image_count": v2["images"] <= v1["images"],
        "image_dedup": v2["duplicate_images"] == 0,
    }
    if classification:
        gates["live_v2_state"] = live_state
    return {
        "lane": lane,
        "class": classification or "runner_fixture",
        "v1_source": "recorded_observations" if "observedState" in scenario["v1"] else "recorded_baseline",
        "v1_oracle_scope": ("recorded_turns_only" if "suiteOracle" in scenario and "observedState" not in scenario["v1"]
                            else "supplied_observations" if "observedState" in scenario["v1"] else "runner_fixture"),
        "v2_source": "live_fixture_mcp" if executable is not None else (
            "recorded_observations" if "observedState" in scenario["v2"] else "recorded_projection"
        ),
        "v1": v1,
        "v2": v2,
        "token_reduction_percent": reductions,
        "decision_round_trip_ratio": round(v1["decision_round_trips"] / v2["decision_round_trips"], 4),
        "gates": gates,
        "passed": all(gates.values()),
    }
