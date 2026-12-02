#!/usr/bin/env python3
import base64
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import re
import struct
import sys
import zlib


SCENARIOS = Path(__file__).resolve().parent
SURFACES = ("v1", "v2")
CASES = {
    "desktop/01-notes-10step-226rows": (13, 5),
    "desktop/02-stale-ref-recovery": (5, 5),
    "desktop/03-strict-background-refusal": (2, 2),
    "desktop/04-large-ax-tree-1000nodes-find": (1, 3),
    "desktop/05-visual-crop-dedup": (3, 3),
    "browser/01-settings-10field-60checkboxes": (12, 5),
    "browser/02-large-dom-1000nodes-find": (1, 1),
    "browser/03-stale-ref-navigation": (7, 7),
    "browser/04-two-sessions-borrowed-tab-isolation": (4, 4),
    "browser/05-password-manager-oopif-immunity": (3, 3),
}
REQUIRED_STATE = {
    "desktop/01": "selectedNote focusRef notes/note-17/title notes/note-17/body notes/note-17/checklists notes/note-18/body editCount wrongTargetWrites",
    "desktop/02": "selectedNote notes/note-17/body notes/note-18/body editCount wrongTargetWrites",
    "desktop/03": "frontmostApp frontmostFocus focusChanges dispatchCount tilePosition",
    "desktop/04": "nodeCount dispatchCount",
    "desktop/05": "activeImage dispatchCount warningVisible",
    "browser/01": "fields savedFields notifications saveCount fieldWrites status",
    "browser/02": "nodeCount dispatchCount",
    "browser/03": "url document field documents writeCount wrongTargetWrites",
    "browser/04": "closeCount releasedTabs sessions tabs/tab-a-one/open tabs/tab-a-two/open tabs/tab-user/open tabs/tab-user/owner tabs/tab-user/url tabs/tab-user/revision tabs/tab-b/open tabs/tab-b/owner tabs/tab-b/revision",
    "browser/05": "parentAttached parentGeneration parentDetachCount parentReconnectCount childAttached childDetachCount extensionDispatchCount savedNickname saveCount",
}
ID = re.compile(r"[a-z0-9][a-z0-9-]*\Z")
REVISION = re.compile(r"r([1-9][0-9]*)\Z")
ACHIEVED = "verified_effect"
REFUSED = "refused_before_dispatch"
MISSING = object()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key: {key}")
        result[key] = value
    return result


def reject_constant(value):
    raise ValueError(f"invalid JSON number: {value}")


def load_scenario(path):
    return json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=unique_object,
                      parse_constant=reject_constant)


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def substitute(value, index):
    if isinstance(value, str):
        return value.replace("{i}", str(index))
    if isinstance(value, list):
        return [substitute(item, index) for item in value]
    if isinstance(value, dict):
        return {key: substitute(item, index) for key, item in value.items()}
    return value


def expand_nodes(entries):
    output = []
    for entry in entries:
        if "repeat" not in entry:
            output.append(entry)
            continue
        count, start = entry["repeat"], entry.get("start", 1)
        require(set(entry) <= {"repeat", "start", "node"} and type(count) is int and 1 <= count <= 10000
                and type(start) is int and 1 <= start <= 10000 and "{i}" in entry["node"]["ref"],
                "invalid node series")
        output.extend(substitute(entry["node"], index) for index in range(start, start + count))
    refs, stack = {}, []
    for node in output:
        ref, parent = node["ref"], node.get("parentRef")
        require(ID.fullmatch(ref) and ref not in refs and node["role"], f"invalid or duplicate node ref: {ref}")
        require(not node.get("secure") or "value" not in node, f"secure fixture value: {ref}")
        if parent is None:
            require(not refs, "multiple roots")
        else:
            require(parent in stack, f"invalid pre-order parent for {ref}: {parent}")
            stack = stack[:stack.index(parent) + 1]
        refs[ref] = node
        stack.append(ref)
    return output


def render_tree(nodes, style, overrides):
    require(style in ("ax", "aria"), f"invalid tree style: {style}")
    require(set(overrides) <= {node["ref"] for node in nodes}, "unknown tree override ref")
    lines, depths = [], {}
    for original in nodes:
        ref = original["ref"]
        override = overrides.get(ref, {})
        require(set(override) <= {"label", "value", "focused", "selected", "checked"}, "invalid tree override")
        node = {**original, **override}
        parent = node.get("parentRef")
        depth = depths[parent] + 1 if parent is not None else 0
        depths[ref] = depth
        line = "  " * depth + ("- " if style == "aria" else "") + node["role"]
        if node.get("label") is not None:
            line += " " + canonical(node["label"])
        line += f" [ref={ref}]"
        if node.get("value") is not None:
            line += " value=" + canonical(node["value"])
        for flag in ("focused", "selected"):
            if node.get(flag):
                line += " " + flag
        if node.get("checked") is not None:
            line += " checked=" + canonical(node["checked"])
        lines.append(line)
    return "\n".join(lines)


def materialize_result(result, nodes, images):
    require(type(result["isError"]) is bool and set(result) <= {"isError", "content", "structuredContent"}
            and isinstance(result["content"], list) and result["content"], "invalid MCP result envelope")
    blocks = []
    for block in result["content"]:
        kind = block["type"]
        if kind == "text":
            require(set(block) == {"type", "text"} and isinstance(block["text"], str) and block["text"],
                    "invalid text block")
            blocks.append(block)
        elif kind == "fixture_tree":
            blocks.append({"type": "text", "text": render_tree(nodes, block["style"], block.get("overrides", {}))})
        elif kind == "fixture_image":
            blocks.append({"type": "image", "mimeType": "image/png", "data": images[block["image"]]["data"]})
        else:
            raise ValueError(f"invalid fixture content block: {kind}")
    return {**result, "content": blocks}


def pointer(document, path):
    require(isinstance(path, str) and path.startswith("/") and not re.search(r"~(?![01])", path),
            f"invalid oracle pointer: {path}")
    for segment in path.split("/")[1:]:
        key = segment.replace("~1", "/").replace("~0", "~")
        if isinstance(document, dict):
            document = document.get(key, MISSING)
        elif isinstance(document, list) and re.fullmatch(r"0|[1-9][0-9]*", key) and int(key) < len(document):
            document = document[int(key)]
        else:
            return MISSING
    return document


def check_oracle(scenario, surface, state, turns):
    observed = {"state": state, "turns": {
        ident: {**result, "imageBlockCount": sum(block["type"] == "image" for block in result["content"])}
        for ident, result in turns.items()
    }}
    oracle = scenario["oracle"]
    require(len(turns) == oracle["turns"][surface], f"{surface}: unexpected turn count")
    seen = set()
    for assertion in oracle["shared"] + oracle[surface]:
        path = assertion["path"]
        require(set(assertion) == {"path", "equals"} and path not in seen
                and path.startswith(("/state/", "/turns/")), f"{surface}: invalid or repeated oracle path {path}")
        seen.add(path)
        actual = pointer(observed, path)
        require(actual is not MISSING and canonical(actual) == canonical(assertion["equals"]),
                f"{surface}: oracle mismatch at {path}")
    for ident, result in observed["turns"].items():
        prefix = f"/turns/{ident}"
        evidence = result.get("structuredContent", {})
        needed = set()
        if result["isError"]:
            needed.add(f"{prefix}/isError")
            needed.update(f"{prefix}/structuredContent/{field}" for field in ("error", "outcome", "dispatchCount"))
        if "sameImage" in evidence:
            needed.add(f"{prefix}/imageBlockCount")
            needed.update(f"{prefix}/structuredContent/{field}" for field in ("sameImage", "sha256", "cropOrigin"))
        if "delta" in evidence:
            needed.update(f"{prefix}/structuredContent/{field}" for field in ("baseRevision", "revision", "stepCount", "delta"))
        if "matches" in evidence:
            needed.add(f"{prefix}/structuredContent/matches")
        require(needed <= seen, f"{surface}: missing assertions: {sorted(needed - seen)}")


def validate_synthetic(value):
    if isinstance(value, dict):
        for key, child in value.items():
            validate_synthetic(key)
            if key != "data" or set(value) != {"data", "width", "height", "pixel_sha256"}:
                validate_synthetic(child)
    elif isinstance(value, list):
        for child in value:
            validate_synthetic(child)
    elif isinstance(value, str):
        require(not re.search(r"(?i)/(?:users|home)/[^/\s]+|\b(?:bearer\s+[a-z0-9._-]+|sk-[a-z0-9_-]{12,}|ghp_[a-z0-9]{12,})", value),
                "local user path or credential-shaped fixture string")
        require(not re.search(r"(?<![\w-])(?:\+1[-. ]?)?\(?[2-9]\d{2}\)?[-. ]\d{3}[-. ]\d{4}(?![\w-])", value),
                "telephone-shaped fixture string")
        for host in re.findall(r"[A-Za-z0-9._+-]+@([A-Za-z0-9.-]+\.[A-Za-z]{2,})", value):
            require(host.endswith((".test", ".invalid")), "email outside synthetic namespace")
        for host in re.findall(r"(?i)https?://([^\s/'\"?#]+)", value):
            require(host.endswith((".test", ".invalid")), "HTTP URL outside synthetic namespace")
        for host in re.findall(r"(?i)chrome-extension://([^\s/'\"?#]+)", value):
            require(host == "abcdefghijklmnopabcdefghijklmnop", "unknown synthetic extension origin")


def rgb_pixels(image):
    data = base64.b64decode(image["data"], validate=True)
    require(data[:8] == b"\x89PNG\r\n\x1a\n" and len(data) <= 65536, "invalid PNG envelope")
    cursor, chunks = 8, []
    while cursor < len(data):
        require(cursor + 12 <= len(data), "truncated PNG chunk")
        size, kind = struct.unpack_from(">I4s", data, cursor)
        payload = data[cursor + 8:cursor + 8 + size]
        require(cursor + size + 12 <= len(data), "truncated PNG payload")
        crc, = struct.unpack_from(">I", data, cursor + 8 + size)
        require(crc == zlib.crc32(kind + payload), "bad PNG checksum")
        chunks.append((kind, payload))
        cursor += size + 12
    require([kind for kind, _ in chunks] == [b"IHDR", b"IDAT", b"IEND"] and not chunks[-1][1],
            "expected minimal synthetic PNG without metadata")
    width, height, depth, kind, compression, filtering, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    require((width, height) == (image["width"], image["height"]) and 1 <= width <= 256 and 1 <= height <= 256
            and (depth, kind, compression, filtering, interlace) == (8, 2, 0, 0, 0), "unexpected PNG shape")
    row_size = width * 3 + 1
    decoder = zlib.decompressobj()
    rows = decoder.decompress(chunks[1][1], row_size * height + 1)
    require(decoder.eof and not decoder.unused_data and len(rows) == row_size * height
            and all(rows[offset] == 0 for offset in range(0, len(rows), row_size)), "invalid PNG scanlines")
    pixels = b"".join(rows[offset + 1:offset + row_size] for offset in range(0, len(rows), row_size))
    require(hashlib.sha256(pixels).hexdigest() == image["pixel_sha256"], "pixel digest mismatch")
    return pixels


def mutation_steps(tool, args):
    if tool == "act":
        steps = args["steps"]
        require(isinstance(steps, list) and 1 <= len(steps) <= 4, "fixture batch must have one to four steps")
        return steps
    if tool in ("set_value", "browser_type"):
        return [{"op": "set", "ref": args.get("on", args.get("target")),
                 "value": args.get("value", args.get("text"))}]
    if tool == "browser_select_option":
        require(len(args["values"]) == 1, "fixture expects exactly one selected option")
        return [{"op": "set", "ref": args["target"], "value": args["values"][0]}]
    if tool == "browser_fill_form":
        return [{"op": "set", "ref": field["target"], "value": field["value"]} for field in args["fields"]]
    if tool == "browser_act":
        if args["op"] == "fill_form":
            require(1 <= len(args["fields"]) <= 4, "fixture batch must have one to four fields")
            return [{"op": "set", **field} for field in args["fields"]]
        if args["op"] == "type":
            return [{"op": "set", "ref": args["ref"], "value": args["text"]}]
        require(args["op"] == "click", "unexpected browser action")
        return [{"op": "click", "ref": args["ref"]}]
    if tool in ("click", "browser_click"):
        return [{"op": "click", "ref": args.get("on", args.get("target"))}]
    if tool == "drag":
        return [{"op": "drag", "ref": args["from"], "to": args["to"]}]
    return []


def inject_event(state, event, revision):
    kind, args = event["kind"], event["arguments"]
    if "revision" in args:
        require(args["revision"] == f"r{revision + 1}", "event must publish the next revision")
        revision += 1
    if kind == "select_note":
        require(args["note"] in state["notes"] and args["note"] != state["selectedNote"], "invalid note switch")
        state["selectedNote"] = args["note"]
    elif kind == "navigate":
        require(args["field"] in state["documents"][args["document"]] and state["url"] != args["url"],
                "navigation must select a different URL and a known field")
        require(args["navigation"] in ("same_document", "cross_document")
                and (args["document"] == state["document"]) == (args["navigation"] == "same_document"),
                "navigation type disagrees with document identity")
        state.update({key: args[key] for key in ("url", "document", "field")})
    elif kind == "show_warning":
        state.update(activeImage=args["image"], warningVisible=True)
    elif kind in ("attach_oopif", "detach_oopif"):
        attaching = kind == "attach_oopif"
        require(args["parent"] == state["parent"] and state["parentAttached"] and state["childAttached"] != attaching
                and args["frame"] == "manager-frame", "incorrect frame or frame lifecycle")
        state["childAttached"] = attaching
        if not attaching:
            state["childDetachCount"] += 1
    else:
        raise ValueError(f"unknown fixture event {kind}")
    return revision


def apply_step(state, step):
    ref, op, value = step["ref"], step["op"], step.get("value")
    changes = {}
    if "notes" in state:
        note = state["notes"][state["selectedNote"]]
        if op == "set" and ref == "body":
            title = value.split("\n", 1)[0]
            changes["body"] = value
            if title != note["title"]:
                changes[f"{state['selectedNote']}:title"] = title
            note.update(body=value, title=title)
            state["editCount"] += 1
        elif op == "click" and ref == "checklist":
            note["checklists"] += 1
            state["editCount"] += 1
            changes["checklist:insertions"] = note["checklists"]
        elif op == "click" and ref in state["notes"]:
            state["selectedNote"] = ref
        else:
            raise ValueError("unsupported Notes mutation")
    elif "documents" in state:
        require(op == "set" and ref == state["field"], "write targets an inactive navigation binding")
        state["documents"][state["document"]][ref] = value
        state["writeCount"] += 1
    elif "fields" in state:
        if op == "set" and ref in state["fields"]:
            state["fields"][ref] = value
            state["fieldWrites"] += 1
            changes[ref] = value
        elif op == "click" and ref == "save":
            state.update(savedFields=state["fields"].copy(), status="Saved", saveCount=state["saveCount"] + 1)
            changes["save-status"] = state["status"]
        else:
            raise ValueError("unsupported form mutation")
    elif "nickname" in state:
        require(state["parentAttached"], "parent page is detached")
        if op == "set" and ref == "nickname":
            require(state["childAttached"], "fill must run while extension child is attached")
            state["nickname"] = value
        elif op == "click" and ref == "save":
            require(not state["childAttached"], "save must run after extension child detaches")
            state.update(savedNickname=state["nickname"], saveCount=state["saveCount"] + 1)
        else:
            raise ValueError("unsupported parent page mutation")
    else:
        raise ValueError("mutation unexpectedly reached a read-only fixture")
    return changes


def close_tabs(state, session):
    closed, released = [], []
    require(state["sessions"][session] == "connected", "duplicate browser_close")
    for tab_id, tab in state["tabs"].items():
        if tab["owner"] != session or not tab["open"]:
            continue
        if tab["provenance"] == "borrowed":
            tab["owner"] = None
            released.append(tab_id)
        elif tab["provenance"] in ("created", "created-popup"):
            tab["open"] = False
            closed.append(tab_id)
    state["sessions"][session] = "disconnected"
    state["closeCount"] += len(closed)
    state["releasedTabs"].extend(released)
    return {"closed": closed, "released": released, "disconnected": session}


def replay_state(scenario, surface, nodes, results):
    initial = scenario["initial_state"]
    state = deepcopy(initial["backend"])
    current = int(REVISION.fullmatch(initial["revision"])[1])
    observed, injected, requests, cursors = {}, set(), set(), set()
    refs = {node["ref"]: node for node in nodes}
    known_refs = set(refs) | {ref for document in state.get("documents", {}).values() for ref in document}
    for turn in scenario[surface]:
        tool, args, session = turn["tool"], turn["arguments"], turn["session"]
        result = results[turn["id"]]
        evidence = result.get("structuredContent", {})
        before = turn.get("before", [])
        for event_id in before:
            require(event_id not in injected, f"repeated fixture event {event_id}")
            injected.add(event_id)
            current = inject_event(state, scenario["events"][event_id], current)
        if "lane" in args:
            require(args["lane"] == scenario["sessions"][session]["laneID"], "action bound to wrong lane")
        if "id" in args:
            request = (session, args["id"])
            require(ID.fullmatch(args["id"]) and request not in requests, "invalid or duplicate request ID")
            requests.add(request)
        for key in ("root", "ref", "tab"):
            if key in args:
                require(args[key] in known_refs, f"unknown {key}: {args[key]}")
        if "cursor" in args:
            require((session, args["cursor"], current) in cursors, "cursor not issued within this session and revision")
        if evidence.get("cursor"):
            cursors.add((session, evidence["cursor"], current))
        steps = mutation_steps(tool, args)
        if steps:
            receipt = args.get("at", args.get("snapshot"))
            require(session in observed, "mutation before observing a target")
            if receipt is not None:
                require(receipt == f"r{observed[session]}", "request receipt differs from last observed revision")
            for step in steps:
                require(step["ref"] in known_refs and ("to" not in step or step["to"] in known_refs),
                        f"unknown step ref: {step}")
            stale = observed[session] != current
            blocked = state.get("routeTier") == 3 and not scenario["sessions"][session]["allowForeground"]
            if stale or blocked:
                error = "stale_ref" if stale else "foreground_disallowed"
                require(result["isError"] and evidence.get("error") == error and evidence.get("outcome") == REFUSED
                        and evidence.get("dispatchCount") == 0, f"refusal evidence missing for {error}")
                continue
            require(not result["isError"] and evidence.get("outcome") == ACHIEVED, "successful edit not verified")
            changes = {}
            for step in steps:
                changes.update(apply_step(state, step))
            if "delta" in evidence:
                require(evidence["delta"] == changes and evidence["baseRevision"] == f"r{current}"
                        and evidence["stepCount"] == len(steps), "delta disagrees with dispatched steps")
            current += 1
            observed[session] = current
        elif tool == "browser_close":
            fields = close_tabs(state, session)
            require(all(evidence.get(key) == item for key, item in fields.items()), "tab cleanup evidence mismatch")
        elif tool == "browser_tabs":
            visible = [tab for tab, value in state["tabs"].items() if value["open"] and value["owner"] == session]
            require(state["sessions"][session] == "connected" and evidence["tabs"] == visible, "tab scope mismatch")
        else:
            require(not result["isError"], "unexpected observation error")
            if "field" in evidence and "documents" in state:
                require(evidence["field"] == state["field"] and evidence["document"] == state["document"],
                        "recovery observation bound to the wrong field or document")
            if "selectedNote" in evidence:
                require(evidence["selectedNote"] == state["selectedNote"], "observation reported the wrong selection")
            observed[session] = current
        if "revision" in evidence:
            expected = state["tabs"]["tab-b"]["revision"] if tool == "browser_tabs" else f"r{current}"
            require(evidence["revision"] == expected, "response revision disagrees with state")
    require(injected == set(scenario["events"]), "missing fixture event in transcript")
    return state


def validate_workload(scenario, nodes):
    case = scenario["id"]
    backend = scenario["initial_state"]["backend"]
    if "226rows" in case:
        rows = [node for node in nodes if node["role"] == "AXRow"]
        require([node["ref"] for node in rows] == [f"note-{index}" for index in range(1, 227)]
                and [node["ref"] for node in rows if node.get("selected")] == ["note-17"], "Notes sidebar fixture mismatch")
        batches = [len(turn["arguments"]["steps"]) for turn in scenario["v2"] if turn["tool"] == "act"]
        require(batches == [3, 3, 2, 2] and [node["ref"] for node in nodes if node.get("focused")] == ["body"]
                and any(node["ref"] == "checklist" and node["role"] == "AXButton" for node in nodes),
                "incorrect Notes edit batches, focus, or checklist action")
    elif "60checkboxes" in case:
        require(sum(node["role"] == "checkbox" and node.get("checked") is False for node in nodes) == 60
                and len(backend["fields"]) == 10, "invalid Preferences fixture")
        fills = [turn["result"]["structuredContent"]["stepCount"] for turn in scenario["v2"]
                 if turn["result"]["structuredContent"].get("operation") == "fill_form"]
        require(fills == [4, 3, 3], "incorrect bulk fill sequence")
    elif "1000nodes" in case:
        require(len(nodes) == backend["nodeCount"] == 1000, "large tree must expand to 1,000 nodes")
        refs = {node["ref"]: node for node in nodes}
        matches, expected, pages = [], [], []
        for turn in scenario["v2"]:
            if turn["tool"] not in ("find", "browser_find"):
                continue
            args = turn["arguments"]
            found = turn["result"]["structuredContent"]["matches"]
            matches.extend(found)
            pages.append(turn)
            require(1 <= len(found) <= args.get("k", args.get("limit")) == 5, "find exceeded its result limit")
            expected = []
            for node in nodes:
                parent, ancestors = node.get("parentRef"), []
                while parent is not None:
                    ancestors.append(parent)
                    parent = refs[parent].get("parentRef")
                if (args["root"] in ancestors and node["role"] == args["role"]
                        and node.get("label") == args.get("query", args.get("text"))):
                    expected.append({"ref": node["ref"], "ancestorContext": " > ".join(
                        refs[ref]["label"] for ref in reversed(ancestors) if refs[ref]["role"] != "AXWindow")})
        require(matches == expected and len(matches) in (3, 7), "scoped find matches or ancestors are inconsistent")
        if scenario["lane"] == "desktop":
            first = scenario["v2"][0]["result"]["structuredContent"]
            require(first["partial"] and 0 < first["records"] <= 40 and first["cursor"], "missing bounded first AX view")
            require([len(page["result"]["structuredContent"]["matches"]) for page in pages] == [5, 2]
                    and pages[1]["arguments"].get("cursor") == pages[0]["result"]["structuredContent"]["cursor"]
                    and pages[1]["result"]["structuredContent"]["cursor"] is None, "invalid AX continuation")
        else:
            require(len(pages) == 1 and all(block["type"] == "text" for block in pages[0]["result"]["content"]),
                    "scoped DOM lookup must return matches without a tree dump")
    elif "visual-crop" in case:
        images = scenario["initial_state"]["images"]
        pixels = {image_id: rgb_pixels(image) for image_id, image in images.items()}
        roi = scenario["v2"][0]["arguments"]["roi"]
        for label in ("clear", "warning"):
            full_id, crop_id = f"full-{label}", f"crop-{label}"
            stride = images[full_id]["width"] * 3
            horiz = roi["x"] * 3
            recrop = b"".join(pixels[full_id][row * stride + horiz:row * stride + horiz + roi["width"] * 3]
                              for row in range(roi["y"], roi["y"] + roi["height"]))
            require(recrop == pixels[crop_id], "crop not present at the declared full-image ROI")
        clear, warning = pixels["crop-clear"], pixels["crop-warning"]
        changed = [offset // 3 for offset in range(0, len(clear), 3) if clear[offset:offset + 3] != warning[offset:offset + 3]]
        require(changed == [4 * roi["width"] + 22], "warning must change exactly its declared pixel")
        for turn, model in zip(scenario["v2"], (1, 0, 1)):
            content = turn["result"]["content"]
            require(turn["arguments"]["roi"] == roi and sum(block["type"] == "fixture_image" for block in content) == model,
                    "ROI or dedup image counts changed")


def validate(path):
    scenario = load_scenario(path)
    case_key = f"{path.parent.name}/{path.stem}"
    require(type(scenario["schema_version"]) is int and scenario["schema_version"] == 1, "unsupported schema version")
    require(path.stem == scenario["id"] and path.parent.name == scenario["lane"], "filename or lane mismatch")
    require(all(isinstance(scenario[key], str) and scenario[key].strip() for key in ("prompt", "final")), "missing script text")
    validate_synthetic(scenario)
    initial = scenario["initial_state"]
    nodes = expand_nodes(initial["nodes"])
    require(ID.fullmatch(initial["target"]) and (not nodes or nodes[0]["ref"] == initial["target"]), "unknown initial target")
    images = initial.get("images", {})
    sessions = scenario["sessions"]
    require(sessions and len({context["clientID"] for context in sessions.values()}) == len(sessions), "duplicate session client")
    for session_id, context in sessions.items():
        require(ID.fullmatch(session_id) and context["clientID"].startswith("fixture-client-")
                and context["laneID"] == f"fixture-{scenario['lane']}"
                and context["laneKind"] == ("desktop" if scenario["lane"] == "desktop" else "chrome")
                and context["allowForeground"] is context["allowClipboard"] is False
                and type(context["generation"]) is int and context["generation"] == 1, "invalid synthetic session context")
    oracle = scenario["oracle"]
    require(bool(oracle["shared"]) and all(item["path"].startswith("/state/") for item in oracle["shared"]),
            "missing independent backing-state assertions")
    state_paths = {item["path"] for item in oracle["shared"]}
    required_paths = {f"/state/{suffix}" for suffix in REQUIRED_STATE[case_key[:10]].split()}
    require(required_paths <= state_paths, f"missing backing-state assertions: {sorted(required_paths - state_paths)}")
    states = []
    for surface, count in zip(SURFACES, CASES[case_key]):
        transcript = scenario[surface]
        require(len(transcript) == count == oracle["turns"][surface] and bool(oracle[surface]),
                f"{surface}: missing transcript or wrong turn count (expected {count})")
        turns = {}
        for index, turn in enumerate(transcript, 1):
            require(turn["id"] == f"t{index:02}" and turn["session"] in sessions and re.fullmatch(r"[a-z_]+", turn["tool"])
                    and isinstance(turn["arguments"], dict) and isinstance(turn.get("before", []), list),
                    f"{surface}: invalid turn {index}")
            turns[turn["id"]] = materialize_result(turn["result"], nodes, images)
        state = replay_state(scenario, surface, nodes, turns)
        check_oracle(scenario, surface, state, turns)
        states.append(state)
    require(states[0] == states[1], "v1/v2 backing-state parity failed")
    validate_workload(scenario, nodes)
    return tuple(len(scenario[surface]) for surface in SURFACES)


def main():
    paths = sorted(SCENARIOS.rglob("*.json"))
    found = {str(path.relative_to(SCENARIOS).with_suffix("")) for path in paths}
    if found != CASES.keys():
        print(f"Scenario set differs: missing={sorted(CASES.keys() - found)}, extra={sorted(found - CASES.keys())}", file=sys.stderr)
        return 1
    failures = 0
    for path in paths:
        try:
            baseline, compact = validate(path)
            print(f"PASS {path.relative_to(SCENARIOS)} (v1: {baseline}, v2: {compact} decision turns)")
        except (ValueError, KeyError, TypeError, IndexError, AttributeError, OSError, struct.error, zlib.error) as error:
            failures += 1
            print(f"FAIL {path.relative_to(SCENARIOS)}: {error}", file=sys.stderr)
    print(f"{len(paths) - failures}/{len(paths)} synthetic scenarios validated.")
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
