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

Strings outside the safe ASCII atom grammar use escaped quotes. In particular, operators cannot start an unquoted ref or label; literal `null` and labels that look like state flags are quoted. Read delimiters only outside quoted strings.

A header `lane old>new` introduces an ordered patch: `-ref` removes, `+record` inserts, and `~ref` changes only the fields listed. `=null` clears a value, while `empty` sets it to the empty string. `+="suffix"` appends the decoded suffix to the previously delivered complete value. A subsequent `more=text` describes the result, not the previous value. The ordinary value form replaces the whole value.

For an insertion, `after=ref` identifies both its immediate predecessor and its parent; `parent=ref` with no predecessor inserts first under that parent. Neither means first at the root. For an existing record, no placement fields means no move; `after=null` moves it to the front of its siblings. A reparent explicitly names the new parent (`parent=null` for the root) and, when not first, its predecessor.

A `find` header gives the known match total or `partial total=?`. Matches retain ranked order. A single match may end in `in=` followed by its ancestor ref, role, and optional label. An `in=` line groups only the indented matches immediately following it. Every structured match still carries its own ancestor context.
