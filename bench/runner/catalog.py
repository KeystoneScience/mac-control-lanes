from tokenizer import canonical_json, fingerprint


LANES = ("desktop", "chrome", "unified")


def normalize_catalog(document):
    if isinstance(document, dict) and "result" in document:
        document = document["result"]
    if isinstance(document, dict):
        if document.get("nextCursor") is not None:
            raise ValueError("Catalog export contains an unresolved nextCursor")
        document = document.get("tools")
    if not isinstance(document, list):
        raise ValueError("Expected a tools/list result or tool array")
    tools = []
    names = set()
    for record in document:
        if not isinstance(record, dict) or not isinstance(record.get("name"), str) or not record["name"]:
            raise ValueError("Invalid catalog tool name")
        tool = dict(record)
        if "parameters" in tool:
            if "inputSchema" in tool:
                raise ValueError("Tool specifies both parameters and inputSchema")
            tool["inputSchema"] = tool.pop("parameters")
        if not isinstance(tool.get("inputSchema"), dict):
            raise ValueError("Invalid tool input schema")
        if tool["name"] in names:
            raise ValueError("Duplicate catalog tool name")
        names.add(tool["name"])
        tools.append(tool)
    return {"tools": sorted(tools, key=lambda tool: tool["name"])}


def catalog_metrics(payload):
    return {"tools": len(payload["tools"]), **fingerprint(canonical_json(payload))}


def load_frozen(document):
    if document["version"] != 1:
        raise ValueError("Unsupported frozen catalog version")
    frozen = document["catalogs"]
    payloads = {lane: normalize_catalog(frozen[lane]["payload"]) for lane in LANES[:2]}
    payloads["unified"] = normalize_catalog(payloads["desktop"]["tools"] + payloads["chrome"]["tools"])
    measured = {lane: catalog_metrics(payload) for lane, payload in payloads.items()}
    for lane, size in zip(LANES, (28, 46, 74)):
        if measured[lane] != frozen[lane]["metrics"] or measured[lane]["tools"] != size:
            raise ValueError(f"Frozen {lane} catalog fingerprint or count changed")
    return measured
