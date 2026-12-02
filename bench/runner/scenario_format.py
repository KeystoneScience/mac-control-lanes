from tokenizer import canonical_json


def substitute(value, index):
    if isinstance(value, str):
        return value.replace("{i}", str(index))
    if isinstance(value, list):
        return [substitute(item, index) for item in value]
    if isinstance(value, dict):
        return {key: substitute(item, index) for key, item in value.items()}
    return value


def expand_nodes(entries):
    nodes = []
    for entry in entries:
        if "repeat" in entry:
            start = entry.get("start", 1)
            count = entry["repeat"]
            if type(start) is not int or start < 1 or type(count) is not int or not 1 <= count <= 10000:
                raise ValueError("Invalid fixture node repeat")
            nodes.extend(substitute(entry["node"], index) for index in range(start, start + count))
        else:
            nodes.append(entry)
    return nodes


def render_tree(nodes, style, overrides):
    if style not in ("ax", "aria"):
        raise ValueError("Invalid fixture tree style")
    lines, depths = [], {}
    for original in nodes:
        ref = original["ref"]
        node = {**original, **overrides.get(ref, {})}
        parent = node.get("parentRef")
        depth = depths[parent] + 1 if parent is not None else 0
        if ref in depths:
            raise ValueError("Duplicate fixture tree ref")
        depths[ref] = depth
        line = "  " * depth + ("- " if style == "aria" else "") + node["role"]
        if node.get("label") is not None:
            line += " " + canonical_json(node["label"])
        line += f" [ref={ref}]"
        if node.get("value") is not None:
            line += " value=" + canonical_json(node["value"])
        if node.get("focused"):
            line += " focused"
        if node.get("selected"):
            line += " selected"
        if node.get("checked") is not None:
            line += " checked=" + canonical_json(node["checked"])
        lines.append(line)
    return "\n".join(lines)


def materialize_result(result, nodes, images):
    content = []
    for block in result["content"]:
        if block["type"] == "fixture_tree":
            content.append({"type": "text", "text": render_tree(nodes, block["style"], block.get("overrides", {}))})
        elif block["type"] == "fixture_image":
            content.append({"type": "image", "mimeType": "image/png", "data": images[block["image"]]["data"]})
        elif block["type"] in ("text", "image", "audio", "resource", "resource_link"):
            content.append(block)
        else:
            raise ValueError("Unknown fixture content block type")
    return {**result, "content": content}


def prepare_scenario(document, family, path, evidence=None):
    if "schema_version" not in document:
        return document
    if document["schema_version"] != 1 or document["id"] != path.stem or document["lane"] != family:
        raise ValueError("Scenario schema version, filename, or lane mismatch")
    nodes = expand_nodes(document["initial_state"]["nodes"])
    images = document["initial_state"].get("images", {})
    suite_oracle = document["oracle"]
    if not any(suite_oracle[key] for key in ("shared", "v1", "v2")):
        raise ValueError("Scenario requires independent oracle postconditions")
    scenario = {
        "version": 1,
        "id": document["id"],
        "prompt": document["prompt"],
        "fixture": str(path.resolve()),
        "suiteOracle": suite_oracle,
    }
    for surface in ("v1", "v2"):
        observed = (evidence or {}).get(surface)
        rounds, ids = [], set()
        for turn in document[surface]:
            ident = turn["id"]
            if ident in ids:
                raise ValueError("Duplicate scenario turn ID")
            ids.add(ident)
            call = {
                "name": turn["tool"],
                "arguments": turn["arguments"],
                "result": (observed["turns"][ident] if observed is not None
                           else materialize_result(turn["result"], nodes, images)),
                "fixtureTurn": {"id": ident, "session": turn["session"], "events": turn.get("before", [])},
            }
            if turn["session"] not in document["sessions"] or any(event not in document["events"] for event in call["fixtureTurn"]["events"]):
                raise ValueError("Scenario references an unknown session or event")
            rounds.append({"calls": [call]})
        projection = {"rounds": rounds, "finalText": document["final"]}
        if observed is not None:
            if set(observed["turns"]) != ids or not isinstance(observed["state"], dict):
                raise ValueError("Replay observations do not match scenario turns or backing-state shape")
            projection["observedState"] = observed["state"]
        scenario[surface] = projection
    return scenario
