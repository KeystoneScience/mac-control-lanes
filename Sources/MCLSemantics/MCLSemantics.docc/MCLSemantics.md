# ``MCLSemantics``

A full outline starts with `lane revision`. The header has no mode word unless the view is partial, reset, or unchanged. Indentation identifies the parent of each record; the first two fields are its exact ref and normalized role. Its optional label follows. For example:

```
N1 r1
e2 list Notes rows=1/226
 r17 row "Project note 17" selected
e31 edit Body focused empty !fill
```

`rows=shown/total` and `items=shown/total` count repeated siblings, not arbitrary children. A partial source scan reports `seen`, `total=?`, and `shown` separately: the observed count is not a total. A partial view is never a basis for a removal.

| Record field | Meaning |
| --- | --- |
| `=text`, `="two words"` | Value, not label. A missing value field in a full view means no value was supplied. |
| `empty`, `=<redacted>` | Known empty string or secure value. Literal `"<redacted>"` is quoted and is not a security marker. |
| `!fill`, `!click,press` | Complete list of reported actions. |
| `checked`, `unchecked` | Known Boolean state. Neither flag means the check state was not supplied. |
| `focused`, `selected`, `disabled`, `offscreen` | Non-default state. |
| `more=text` | The value is an excerpt. |
| `id=…` | Source accessibility identifier, when reported on a non-secure node. |

Strings outside the safe ASCII atom grammar use escaped quotes. In particular, operators cannot start an unquoted ref or label; literal `null` and labels that look like state flags are quoted. Read delimiters only outside quoted strings.

Excerpts end on a grapheme boundary. If the cut would leave an open bidi embedding, override, or isolate, the excerpt ends before that opener. A complete value is not rewritten; the compact spelling escapes format controls. Optional `box=x,y,width,height` uses finite decimal coordinates; integral doubles need no `.0` suffix.

A missing parent makes the source partial; its uniquely identified child can still be shown as a detached root. Empty or duplicate refs, ambiguous descendants, and cyclic components are not addressable. They count as omissions and cannot establish a complete diff baseline or search total. An empty *complete* scan, in contrast, has a known zero search total.

A header `lane old>new` introduces an ordered patch: `-ref` removes, `+record` inserts, and `~ref` changes only the fields listed. `=null` clears a value, while `empty` sets it to the empty string. `+="suffix"` appends the decoded suffix to the previously delivered complete value. A subsequent `more=text` describes the result, not the previous value. The ordinary value form replaces the whole value.

For an insertion, `after=ref` identifies both its immediate predecessor and its parent; `parent=ref` with no predecessor inserts first under that parent. Neither means first at the root. For an existing record, no placement fields means no move; `after=null` moves it to the front of its siblings. A reparent explicitly names the new parent (`parent=null` for the root) and, when not first, its predecessor.

A `find` header gives the known match total or `partial total=?`. Matches retain ranked order. A single match may end in `in=` followed by its ancestor ref, role, and optional label. An `in=` line groups only the indented matches immediately following it. Every structured match still carries its own ancestor context.

The in-memory receipt cache keeps at most eight baselines per client/target. All scopes share a 2 MiB accounting budget for retained text, fields, and entry overhead, not a process RSS limit. Least-recently-used entries are evicted first; five minutes without access expires a receipt. An oversized view is still returned but its receipt cannot be used for a delta. Image deduplication keeps only delivery metadata, for at most 256 client/target pairs, with an 8 KiB limit on variable metadata per entry. Eviction, expiry, force, or oversize means a fresh image, not an unverified hit.
