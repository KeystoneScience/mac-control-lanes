# Deterministic scenario format (v1)

These JSON files are authored synthetic workload scripts, not captured MCP traffic or live Mac/Chrome evidence. They require no app, account, network, or installed extension. Read only `desktop/*.json` and `browser/*.json`; order files by path. A scenario is a UTF-8 JSON object with these members:

| Member | Meaning |
| --- | --- |
| `schema_version` | Integer `1`. Reject unknown versions. |
| `id`, `lane` | Stable case ID (the filename stem) and `desktop` or `browser` (the parent directory). |
| `prompt`, `final` | Scripted user request and assistant final message, identical for both surfaces. |
| `sessions` | Map from synthetic session name to `clientID`, `laneID`, `laneKind`, `allowForeground`, `allowClipboard`, and `generation` (`SessionContext` keys); set `surface` to `compat` for v1 or `compact` for v2. Sessions/targets are already open; count discovery and catalog separately. |
| `initial_state` | `target`, `revision`, semantic `nodes`, and scenario-specific `backend` state. Optional `images` holds named synthetic PNGs. Reset everything, including caches and tab leases, before each replay. |
| `events` | Map of named, explicit fixture-side changes (described below). `{}` is valid. |
| `v1`, `v2` | Ordered arrays of scripted decision turns; one tool call and one result per turn. |
| `oracle` | Independent exact-value checks on recorded observations and resulting backing state. |

## Fixture data

`nodes` contains semantic nodes in pre-order, or `{ "repeat": N, "start": S, "node": { ... } }` entries. Expand a repeat in ascending order, replacing all literal `{i}` substrings in string values with the unpadded decimal integers `S…S+N−1`; `start` defaults to `1`. No arbitrary interpolation, sorting, or evaluation. Node refs are unique within the expanded tree; `parentRef` references an earlier node. Node fields are `SemanticNode` keys. Supply `focused=false`, `selected=false`, `enabled=true`, `secure=false`, `visible=true`, and `actions=[]` when absent before decoding as Swift `SemanticNode`; other missing fields are optional. `backend` is an ordinary JSON object of scenario-specific state, not an MCP response. Stable fixture refs and aliases are not production handles.

Each event is `{ "kind": ..., "arguments": ... }`. Execute it synchronously at the fixture adapter just before the indicated call, not as a model turn:

- `select_note`: external note selection changes the editor binding and invalidates the prior receipt. `note`, `revision` are explicit.
- `navigate`: same-document history or cross-document navigation changes `url`, `revision`, and the active `field`; `navigation` distinguishes them. `document` is unchanged for same-document and changed for cross-document. In this fixture, both invalidate held refs. Field-specific values are stored independently in `backend.documents`.
- `show_warning`: switches the captured raster to `image`, at the given `revision`; the requested geometry does not change.
- `attach_oopif`, `detach_oopif`: deliver a child-target attach/detach for `frame` under `parent`. `url` is a reserved synthetic extension origin on attach. These events must not detach or replace the parent page.

## Transcript

A turn is `{ "id": "t01", "session": "agent-a", "tool": "…", "arguments": {}, "before": [], "result": {} }`. `before` may be omitted; its event IDs are applied in listed order. Turn IDs are local to a surface and sequential. On browser forms compact `browser_act` batches `fill_form` fields and the fixture response carries the resulting revision delta. The tab cleanup case deliberately exercises explicit `browser_close` on both surfaces. The legacy scripts model broad **explicit** observations where specified, not full inline ARIA dumps after every browser mutation.

Desktop compact turns use the design's `view`, `find`, `act`, and `image` vocabulary. A fixture adapter targeting the current native desktop catalog must translate `view`, `find`, and `image` to `observe`, bind revision IDs to `receipt`/`since`, and map the scripted operations to native steps. In particular, the scoped search continuation is an expected fixture behavior, not a claim that the current desktop wire schema exposes a cursor. Scripted compact results include normalized benchmark evidence beyond what any one live tool currently emits.

`result` describes the scripted result and uses `MCPCallResult` keys: `content`, `isError`, and optional `structuredContent`. Content entries are literal `{ "type": "text", "text": ... }`, or one of these fixture-only blocks (expand **before** MCP decoding, replay text projection, or token counting):

- `{ "type": "fixture_tree", "style": "ax" | "aria", "overrides": { "ref": { ... } } }`: expand `initial_state.nodes`, overlay the specified fields by ref, then render every node in pre-order. `overrides` may be absent. Format each line as two ASCII spaces per depth, `- ` for ARIA only, the raw role, an optional space and JSON-quoted label, ` [ref=REF]`, optional ` value=JSON_STRING`, and flags ` focused`, ` selected`, ` checked=true|false` in that order. JSON string quoting uses standard short escapes, no escaping `/` or non-ASCII, and no optional whitespace. Join with LF and no trailing LF into one text block. This is a fixture renderer, not an assertion about upstream typography.
- `{ "type": "fixture_image", "image": "..." }`: substitute `{ "type": "image", "mimeType": "image/png", "data": IMAGE.data }`. `initial_state.images` records width, height, raw RGB row-major SHA-256 (`pixel_sha256`), and standard base64 PNG `data`; it is not a real screenshot. A dedup hit must contain zero `image` blocks, not a zero-length image or an image placeholder.

Retain surfaced text and structured payloads as the runner's client projection specifies. Do not count recipe JSON, injected events, expected oracle data, or base64 as model-facing text. Include fixture image blocks in attachment accounting. Do not use the scripted `result` as proof that an implementation was correct; it is the expected transcript/reference projection, not an independently observed outcome.

## Oracle

`oracle.turns` gives expected decision-turn counts keyed by surface. Each array `oracle.shared`, `oracle.v1`, and `oracle.v2` contains `{ "path": <RFC 6901 JSON Pointer>, "equals": <JSON value> }` predicates. For each run, apply `shared` plus its own predicates to a document with `state` (actual fixture backing state after the final turn; the same keys as `initial_state.backend`) and `turns` (actual materialized `MCPCallResult`s keyed by turn ID). An absent key never equals `null`. Arrays are ordered; numbers, booleans, strings, and null retain their JSON types. `/turns/.../imageBlockCount` is the sole derived result field: count only MCP `image` content blocks after expansion. A refused call must be checked for both the error and lack of dispatch/effect; final state checks distinguish them from an undispatched script.

Python runners can import `load_scenario`, `expand_nodes`, `materialize_result`, and `check_oracle` from `validate_scenarios.py`. Swift fixture tests can decode the outer data with `JSONDecoder` into fixture structs plus `JSONValue`, expand the two recipe types, and decode the materialized result as `MCPCallResult`. For stdio replay the runner sends the fixture-only `benchmark/prepareTurn` (`id`, `session`, `events`) before each `tools/call`, then requests `benchmark/state` and expects `{ "state": ... }` with actual backing state. Neither fixture-only method is part of the user-visible trace. For offline comparison the runner's `--evidence-dir` takes matching relative paths with `{ "v1": { "turns": ..., "state": ... }, "v2": ... }`; do not copy oracle values or authored results into this independent evidence.

Stable aliases, revisions, cursor strings, and IDs are fixture-bound; bind them consistently at the fixture seam rather than sending them to a live application. `validate_scenarios.py` checks the authored data and replays logical effects in an isolated Python state model; it does not exercise the native CLI or browser, qualify production results, or measure tokens.
