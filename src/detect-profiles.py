"""Auto-detect local Google Chrome profiles from Chrome's Local State file."""
import argparse
import json
import re
import sys
import tomllib
from pathlib import Path

from settings import CHROME, CONFIG, DEFAULT_REPO, ID, atomic_write

CHROME_DIR_RE = re.compile(r"^(?:Default|Profile ([0-9]+))$")
GENERIC_SLUGS = {"default", "person", "profile", "your-chrome", "chrome"}
PLACEHOLDER_USE = "Describe what this profile is for (optional)"


def _slugify(text):
    slug = re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")
    slug = re.sub(r"-{2,}", "-", slug)
    if not slug:
        return ""
    if not slug[0].isalpha():
        slug = "p-" + slug
    return slug[:32].rstrip("-")


def _is_generic_slug(slug):
    if not slug or slug in GENERIC_SLUGS:
        return True
    return bool(re.fullmatch(r"(?:person|profile)-[0-9]+", slug))


def _unique_id(base, used):
    candidate = base if ID.fullmatch(base) else "profile"
    if candidate not in used:
        used.add(candidate)
        return candidate
    suffix = 2
    while True:
        tag = f"-{suffix}"
        trimmed = candidate[: 32 - len(tag)].rstrip("-") or "p"
        nxt = f"{trimmed}{tag}"
        if nxt not in used and ID.fullmatch(nxt):
            used.add(nxt)
            return nxt
        suffix += 1


def _folder_sort_key(folder):
    if folder == "Default":
        return (0, 0)
    match = CHROME_DIR_RE.fullmatch(folder)
    return (1, int(match.group(1))) if match and match.group(1) else (2, 0)


def detect_profiles(local_state_path=None):
    """Read Chrome's Local State and return detected profile records."""
    path = Path(local_state_path) if local_state_path else (CHROME / "Local State")
    if not path.is_file():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise ValueError(f"Could not read Chrome Local State at {path}: {exc}") from None

    info_cache = data.get("profile", {}).get("info_cache")
    if not isinstance(info_cache, dict):
        return []

    used_ids = set()
    detected = []
    for folder in sorted(info_cache.keys(), key=_folder_sort_key):
        if not CHROME_DIR_RE.fullmatch(folder):
            continue
        entry = info_cache.get(folder)
        if not isinstance(entry, dict) or entry.get("is_ephemeral"):
            continue
        label = (
            (entry.get("name") or "").strip()
            or (entry.get("shortcut_name") or "").strip()
            or (entry.get("gaia_name") or "").strip()
            or folder
        )
        account = (entry.get("user_name") or "").strip()

        base_slug = _slugify(label)
        if _is_generic_slug(base_slug):
            if account and "@" in account:
                base_slug = _slugify(account.split("@", 1)[0])
            elif folder == "Default":
                base_slug = "main"
            else:
                base_slug = _slugify(folder)
        if not base_slug:
            base_slug = "main" if folder == "Default" else _slugify(folder)

        lane_id = _unique_id(base_slug, used_ids)
        detected.append(
            {
                "id": lane_id,
                "directory": folder,
                "label": label,
                "account": account,
                "use": PLACEHOLDER_USE,
            }
        )
    return detected


def _format_profile_table(profile):
    lines = [
        f"[profiles.{profile['id']}]",
        f"directory = {json.dumps(profile['directory'], ensure_ascii=False)}",
        f"label = {json.dumps(profile['label'], ensure_ascii=False)}",
        f"use = {json.dumps(profile['use'], ensure_ascii=False)}",
    ]
    if profile.get("account"):
        lines.append(f"account = {json.dumps(profile['account'], ensure_ascii=False)}")
    return "\n".join(lines) + "\n"


def _parse_mapping(items, flag_name):
    mapping = {}
    for raw in items or ():
        if "=" not in raw:
            raise ValueError(f"{flag_name} must be in KEY=VALUE format: {raw!r}")
        key, value = raw.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not key or not value:
            raise ValueError(f"{flag_name} requires non-empty KEY and VALUE: {raw!r}")
        mapping[key] = value
    return mapping


def apply_overrides(detected, use_map=None, id_map=None, skip_keys=None):
    """Apply --skip, --id, and --use overrides to detected profile records."""
    use_map = dict(use_map or {})
    id_map = dict(id_map or {})
    skip_set = {k.strip() for k in (skip_keys or ()) if k and k.strip()}

    def _find_match(profiles, key):
        for idx, p in enumerate(profiles):
            if p["directory"] == key:
                return idx
        for idx, p in enumerate(profiles):
            if p["id"] == key:
                return idx
        return None

    filtered = []
    matched_skips = set()
    for p in detected:
        if p["directory"] in skip_set or p["id"] in skip_set:
            if p["directory"] in skip_set:
                matched_skips.add(p["directory"])
            if p["id"] in skip_set:
                matched_skips.add(p["id"])
            continue
        filtered.append(dict(p))

    unknown_skips = skip_set - matched_skips
    if unknown_skips:
        raise ValueError(f"Unknown profile for --skip: {', '.join(sorted(unknown_skips))}")

    explicit_ids = set()
    original = [dict(p) for p in filtered]  # resolve every selector against the original IDs
    renames = []
    for key, new_id in id_map.items():
        if not ID.fullmatch(new_id):
            raise ValueError(f"Invalid lane ID for --id ({key}): {new_id!r}")
        idx = _find_match(original, key)
        if idx is None:
            raise ValueError(f"Unknown profile for --id: {key}")
        if new_id in explicit_ids:
            raise ValueError(f"Duplicate lane ID in --id: {new_id}")
        explicit_ids.add(new_id)
        renames.append((idx, new_id))
    for idx, new_id in renames:
        filtered[idx]["id"] = new_id
        filtered[idx]["_explicit_id"] = True

    for key, use_text in use_map.items():
        # --use may name a profile by its new --id, its directory, or its original ID.
        idx = _find_match(filtered, key)
        if idx is None:
            idx = _find_match(original, key)
        if idx is None:
            raise ValueError(f"Unknown profile for --use: {key}")
        filtered[idx]["use"] = use_text

    return filtered


def render_config_update(detected, existing_text=None):
    """Merge newly detected profiles into existing config.toml text (or create fresh).

    Returns (added_profiles, new_text). Existing profile directories are never overwritten.
    """
    existing_dirs = set()
    used_ids = set()
    if existing_text is not None:
        cfg = tomllib.loads(existing_text)
        for key, row in cfg.get("profiles", {}).items():
            used_ids.add(key)
            if isinstance(row, dict) and isinstance(row.get("directory"), str):
                existing_dirs.add(row["directory"])

    added = []
    for item in detected:
        if item["directory"] in existing_dirs:
            continue
        if item.get("_explicit_id"):
            if item["id"] in used_ids:
                raise ValueError(f"Lane ID already in use: {item['id']}")
            lane_id = item["id"]
            used_ids.add(lane_id)
        else:
            lane_id = _unique_id(item["id"], used_ids)
        clean = {k: v for k, v in item.items() if k != "_explicit_id"}
        added.append({**clean, "id": lane_id})
        existing_dirs.add(item["directory"])

    if not added:
        return [], (existing_text or "")

    blocks = "\n".join(_format_profile_table(p) for p in added)
    if existing_text is None or not existing_text.strip():
        header = (
            'engine = "patchright" # or "playwright"\n'
            "# Repository used for auto-updates and bug-to-PR hints.\n"
            f"repo = {json.dumps(DEFAULT_REPO, ensure_ascii=False)}\n\n"
        )
        rendered = header + blocks
    else:
        sep = "\n" if existing_text.endswith("\n\n") else ("\n" if existing_text.endswith("\n") else "\n\n")
        if existing_text.endswith("\n") and not existing_text.endswith("\n\n"):
            sep = "\n"
        elif existing_text.endswith("\n\n"):
            sep = ""
        rendered = existing_text + sep + blocks

    # Validate generated TOML parses cleanly before returning.
    tomllib.loads(rendered)
    return added, rendered


def merge_skip_profiles(existing_text, directories, remove=()):
    """Return config text whose `skip_profiles` adds `directories` and drops `remove` (order kept, no duplicates)."""
    text = existing_text or ""
    current = []
    if text.strip():
        value = tomllib.loads(text).get("skip_profiles", [])
        current = [v for v in value if isinstance(v, str)] if isinstance(value, list) else []
    merged = [d for d in dict.fromkeys([*current, *directories]) if d not in set(remove)]
    if merged == current and text.strip():
        return text
    line = "skip_profiles = " + json.dumps(merged, ensure_ascii=False) + "\n"
    lines = text.splitlines(keepends=True)
    for i, row in enumerate(lines):
        if re.match(r"^skip_profiles\s*=", row):
            lines[i] = line
            break
    else:
        first_table = next((i for i, row in enumerate(lines) if row.lstrip().startswith("[")), len(lines))
        if not text.strip():
            lines = [
                'engine = "patchright" # or "playwright"\n',
                "# Repository used for auto-updates and bug-to-PR hints.\n",
                f"repo = {json.dumps(DEFAULT_REPO, ensure_ascii=False)}\n",
            ]
            first_table = len(lines)
        if first_table and not lines[first_table - 1].endswith("\n"):
            lines[first_table - 1] += "\n"
        lines[first_table:first_table] = [line, "\n"] if first_table < len(lines) else [line]
    rendered = "".join(lines)
    tomllib.loads(rendered)
    return rendered


def write_detected_profiles(config_path=CONFIG, local_state_path=None, dry_run=False, confirm=None):
    """Detect profiles and optionally write them into config_path.

    `confirm` is an optional callable(added_profiles, config_path) -> bool.
    Returns (added_profiles, wrote_file).
    """
    detected = detect_profiles(local_state_path)
    existing_text = config_path.read_text(encoding="utf-8") if config_path.is_file() else None
    added, rendered = render_config_update(detected, existing_text)
    if not added:
        return [], False
    if dry_run:
        return added, False
    if confirm is not None and not confirm(added, config_path):
        return added, False
    atomic_write(config_path, rendered.encode("utf-8"), 0o600)
    return added, True


def main(argv=None):
    parser = argparse.ArgumentParser(description="Auto-detect local Google Chrome profiles into config.toml")
    parser.add_argument("--dry-run", action="store_true", help="Print detected profiles without modifying config.toml")
    parser.add_argument("--yes", action="store_true", help="Write detected profiles without prompting")
    parser.add_argument("--config", type=Path, default=CONFIG, help="Path to config.toml")
    parser.add_argument("--local-state", type=Path, default=None, help="Path to Chrome Local State JSON")
    parser.add_argument(
        "--use",
        action="append",
        default=[],
        metavar="DIR=TEXT",
        help="Set the `use` description for a profile (match by Chrome directory or lane ID; repeatable)",
    )
    parser.add_argument(
        "--id",
        action="append",
        default=[],
        metavar="DIR=ID",
        help="Set the short lane ID for a profile (match by Chrome directory or lane ID; repeatable)",
    )
    parser.add_argument(
        "--skip",
        action="append",
        default=[],
        metavar="DIR",
        help="Skip a detected profile (match by Chrome directory or lane ID; repeatable)",
    )
    args = parser.parse_args(argv)

    detected = detect_profiles(args.local_state)
    if not detected:
        print("No Google Chrome profiles found in Local State.")
        return 0

    skipped_dirs = []
    if args.use or args.id or args.skip:
        kept = apply_overrides(
            detected,
            use_map=_parse_mapping(args.use, "--use"),
            id_map=_parse_mapping(args.id, "--id"),
            skip_keys=args.skip,
        )
        kept_dirs = {p["directory"] for p in kept}
        skipped_dirs = [p["directory"] for p in detected if p["directory"] not in kept_dirs]
        detected = kept

    existing_text = args.config.read_text(encoding="utf-8") if args.config.is_file() else None
    unskipped = []
    if existing_text and existing_text.strip():
        prior_skip = tomllib.loads(existing_text).get("skip_profiles", [])
        prior_skip = set(prior_skip) if isinstance(prior_skip, list) else set()
        # Previously skipped profiles stay out unless this run names them explicitly with --id.
        unskipped = [p["directory"] for p in detected if p.get("_explicit_id") and p["directory"] in prior_skip]
        detected = [
            p for p in detected
            if p.get("_explicit_id") or (p["directory"] not in prior_skip and p["id"] not in prior_skip)
        ]
    added, rendered = render_config_update(detected, existing_text)
    if skipped_dirs or unskipped:
        # Remember exclusions so ./install.sh and bootstrap-chrome never re-add them.
        rendered = merge_skip_profiles(rendered if added else existing_text, skipped_dirs, remove=unskipped)
    if not added and not skipped_dirs and not unskipped:
        print(f"All {len(detected)} detected Chrome profile(s) are already in {args.config}.")
        return 0
    if not added:
        print(f"No new profiles to add; skipping {', '.join(skipped_dirs)}.")

    print(f"Detected {len(added)} new Chrome profile(s):")
    for p in added:
        acct = f" <{p['account']}>" if p.get("account") else ""
        print(f"  - [profiles.{p['id']}] {p['directory']}: {p['label']}{acct}")

    if args.dry_run:
        print("\n--- Preview (dry run; no changes written) ---")
        print("\n".join(_format_profile_table(p) for p in added).rstrip())
        if skipped_dirs:
            print(f"skip_profiles += {skipped_dirs}")
        return 0

    if not args.yes:
        if not sys.stdin.isatty():
            print(f"Non-interactive shell: rerun with --yes to write to {args.config}.")
            return 0
        answer = input(f"Write {len(added)} profile(s) to {args.config}? [Y/n] ").strip().lower()
        if answer not in ("", "y", "yes"):
            print("Skipped writing config.toml.")
            return 0

    atomic_write(args.config, rendered.encode("utf-8"), 0o600)
    note = f"; skip_profiles: {', '.join(skipped_dirs)}" if skipped_dirs else ""
    print(f"Wrote {len(added)} profile(s) to {args.config} (mode 0600){note}.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as error:
        raise SystemExit(str(error))
