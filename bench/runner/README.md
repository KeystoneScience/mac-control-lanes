# Exact token benchmark

Use Python 3.10+ with `python3 -m pip install -r bench/runner/requirements.txt`.
On a fresh machine, `tiktoken` may fetch its encoding assets on first use; run
`python3 bench/runner/tokenizer.py` to prime its cache before offline CI.

```sh
python3 bench/runner/run_bench.py --mode catalog --lanesctl /path/to/lanesctl
python3 bench/runner/run_bench.py --mode tasks --lanesctl /path/to/fixture-capable/lanesctl --evidence-dir /path/to/replay-evidence
python3 bench/runner/run_bench.py --mode all --v2-catalog /path/to/catalog.json --evidence-dir /path/to/replay-evidence
python3 -m unittest discover -s bench/runner -v
```

The runner uses fixture mode only; it never falls back to an installed or
unmocked provider. Catalog discovery initializes MCP and follows every
`tools/list` cursor. An export can be a JSON object keyed by `desktop`, `chrome`,
and `unified`, or a directory with those three `.json` files. Each entry is a
complete `tools/list` result, JSON-RPC response containing that result, or tool
array. `--fixture` replaces the default synthetic catalog fixture path.

## Measurement contract

- The frozen catalog is the v1 Antigravity cache audited at `62a3b46`, not
  a live wire capture. It preserves every tool name, description, and schema;
  host/profile details are not included. Cache `parameters` keys are converted
  to MCP `inputSchema`. Raw source byte counts and concatenated-file hashes
  corroborate the audit without requiring access to those cache files.
- Catalog gates count the normalized `{"tools":[...]}` MCP result: sort the
  tool records by name, sort all object keys, use UTF-8 and compact JSON, and
  omit a trailing newline. Digest and tokenize the entire result once, even
  for the derived unified catalog. For live discovery, wire response lines,
  canonical JSON-RPC response lines and `initialize` instructions are separate
  diagnostics, not part of the equivalent v1 versus v2 catalog gate.
- The task projection is JSONL with a terminating LF, one canonical `[role,
  value]` per record. Warm counts the user message, optional assistant text,
  every tool name and argument object, model-visible results (including any
  repeated text and structured data), and final assistant text. Cold prepends
  the normalized lane catalog and any included initialization instructions.
  The frozen cache contains only tool definitions; legacy instructions are
  not inferred. Both tokenizers encode each full projection as ordinary text;
  per-side component totals are diagnostics and exclude framing. These are
  reference tokens, not provider billing or vision-token estimates.
- Count real MCP `image` blocks separately. Bytes are never tokenized as
  base64. Exact repeated encoded image bytes count as duplicates; oracle
  `imageBlockCount` predicates check whether a particular call emits an image.
- The gates apply per scenario: both oracles pass, both cold and warm
  `o200k_base` reductions reach 50%, decision round-trips improve 2×, and image
  count does not grow or repeat. A decision is a scripted turn, not an MCP
  handshake, event injection or backend substep. No missing or failed case
  is averaged away. `all` writes `bench/baseline/latest-report.json` (override
  with `--report`) even when a gate fails and exits nonzero on failure.

## Task evidence

The shared suite is specified in `bench/scenarios/SCHEMA.md`. The runner
expands fixture trees and images before counting. Without independent state
and results, scripted projections still produce measurements but cannot pass
the suite oracle or qualify implementation parity.

`--evidence-dir` accepts `<family>/<scenario-id>.json`, containing `v1` and/or
`v2` entries of the form `{"state": {...}, "turns": {"t01": <MCP result>, ...}}`.
Use observations captured from an independent fixture adapter, not expected
oracle values copied into the state. Use a catalog export to measure recorded
v2 observations without launching a fixture binary, or add `--recorded-tasks`
to pair recorded task projections with live catalog measurement. V1 always
uses a recording or the scripted reference projection, not the user's
installed desktop or browser.

Live suite replay passes the scenario path to `--fixture`. A stateful fixture
adapter must support fixture-only `benchmark/prepareTurn` with `{id, session,
events}` returning `{"ok":true}`, then standard `tools/call`, and finally
`benchmark/state` returning `{"state": {...}}`. The fixture controls are not
model-visible turns. A binary that only provides static catalog/basic fixture
support fails closed instead of substituting expected outcomes.

For small runner-level tests, the alternative `version: 1` format uses an
instance with `id`, `prompt`, `v1` and `v2` projections, optionally `fixture`,
and `oracle.postconditions`. Each projection contains `rounds` (each with
`calls`: `{name, arguments?, result}`), optionally `startup`, `finalText`, and
`finalState`. Postconditions use `equals` or `exists` and JSON Pointer `path`;
surface-specific locators may instead select a zero-based `round` and `call`
to evaluate the result. Live calls always replace the recorded `result` and
require a result locator for oracle assertions.
