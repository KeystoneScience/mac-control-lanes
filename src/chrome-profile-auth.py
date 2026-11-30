#!/usr/bin/env python3
"""Compare Chrome profile session metadata without opening Chrome or reading secrets."""

import argparse
import tomllib
import datetime as dt
import json
import os
import pathlib
import re
import sqlite3
import sys
from urllib.parse import urlsplit


CHROME_EPOCH_SECONDS = 11_644_473_600
DEFAULT_PROFILE_REGISTRY = pathlib.Path.home() / ".config/mac-control-lanes/config.toml"
DEFAULT_USER_DATA_DIR = pathlib.Path.home() / "Library/Application Support/Google/Chrome"

SITE_ALIASES = {
    "amazon": ("amazon.com",),
    "aws": ("aws.amazon.com", "amazonaws.com"),
    "chatgpt": ("chatgpt.com", "openai.com"),
    "facebook": ("facebook.com", "fb.com"),
    "google": ("google.com",),
    "gmail": ("google.com",),
    "microsoft": ("microsoft.com", "live.com", "office.com"),
    "outlook": ("live.com", "outlook.com", "office.com"),
    "openai": ("openai.com", "chatgpt.com"),
    "x": ("x.com", "twitter.com"),
    "twitter": ("x.com", "twitter.com"),
}

KNOWN_AUTH_COOKIE_NAMES = {
    "aws": {"aws-userinfo", "aws-creds", "aws-session-token", "awsauth"},
    "facebook": {"c_user", "xs", "fr"},
    "google": {"sid", "hsid", "ssid", "sapisid", "lsid", "__secure-1psid"},
    "microsoft": {"estsrequest", "esctx", "x-ms-gateway-slice", "x-ms-cpim-sso"},
    "openai": {"__secure-next-auth.session-token", "oai-client-session-epoch"},
}

AUTH_COOKIE_PATTERN = re.compile(
    r"(?:^|[-_.])(?:auth|authorization|identity|login|session|sess|token|jwt|sid|sso)(?:$|[-_.])",
    re.IGNORECASE,
)
AUTH_PATH_PATTERN = re.compile(r"/(?:account|console|dashboard|login|profile|signin|sign-in|sso)(?:/|$)", re.IGNORECASE)
IGNORED_COOKIE_PATTERN = re.compile(
    r"^(?:csrf|xsrf|csm-hit|dtcookie|_ga|_gid|_gat|hubspotutk|datr|sb|ps_l|ps_n|wd|presence|fr)$",
    re.IGNORECASE,
)


def chrome_user_data_dir():
    configured = os.environ.get("AGENT_CHROME_USER_DATA_DIR")
    if configured:
        return pathlib.Path(configured).expanduser()
    if sys.platform == "darwin":
        return DEFAULT_USER_DATA_DIR
    if sys.platform.startswith("win"):
        local_app_data = os.environ.get("LOCALAPPDATA")
        if local_app_data:
            return pathlib.Path(local_app_data) / "Google/Chrome/User Data"
    return pathlib.Path.home() / ".config/google-chrome"


def read_profiles(registry_path):
    with registry_path.open("rb") as stream:
        cfg = tomllib.load(stream)
    profiles = []
    for key, row in cfg.get("profiles", {}).items():
        folder = row["directory"]
        if not re.fullmatch(r"Default|Profile [0-9]+", folder):
            raise ValueError("Invalid profile directory")
        profiles.append({"directory": folder, "name": row.get("label", key),
                         "account": row.get("account", ""), "use": row.get("use", "")})
    return profiles


def resolve_profiles(requested, profiles):
    if not profiles:
        return []
    if not requested:
        return profiles
    resolved = []
    for needle in requested:
        folded = needle.casefold().strip()
        matches = [
            profile
            for profile in profiles
            if folded in {profile["directory"].casefold(), profile["name"].casefold()}
        ]
        if not matches:
            matches = [
                profile
                for profile in profiles
                if folded in profile["directory"].casefold() or folded in profile["name"].casefold()
            ]
        if not matches:
            raise ValueError(
                f"Unknown Chrome profile {needle!r}. Available friendly names: "
                + ", ".join(profile["name"] for profile in profiles)
            )
        if len(matches) > 1:
            raise ValueError(
                f"Chrome profile {needle!r} is ambiguous. Choose one of: "
                + ", ".join(profile["name"] for profile in matches)
            )
        if matches[0] not in resolved:
            resolved.append(matches[0])
    return resolved


def normalize_site(site):
    raw = str(site or "").strip()
    if not raw:
        raise ValueError("site is required, for example 'Facebook', 'AWS', or 'example.com'")
    lookup = raw.casefold().strip()
    if lookup in SITE_ALIASES:
        return raw, SITE_ALIASES[lookup]
    parsed = urlsplit(raw if "://" in raw else f"https://{raw}")
    host = (parsed.hostname or "").casefold().strip(".")
    if not host:
        token = re.sub(r"[^a-z0-9.-]", "", lookup)
        if token in SITE_ALIASES:
            return raw, SITE_ALIASES[token]
        host = token
    if host.startswith("www."):
        host = host[4:]
    if "." not in host:
        for alias, domains in SITE_ALIASES.items():
            if alias in host or host in alias:
                return raw, domains
    if not re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)*", host):
        raise ValueError("Use a site name or hostname")
    return raw, (host,)


def chrome_time(value):
    if not value:
        return None
    try:
        seconds = (int(value) / 1_000_000) - CHROME_EPOCH_SECONDS
        if seconds <= 0:
            return None
        return dt.datetime.fromtimestamp(seconds, dt.timezone.utc).isoformat().replace("+00:00", "Z")
    except (OverflowError, OSError, ValueError, TypeError):
        return None


def cookie_hosts_match(host, domains):
    host = str(host or "").casefold().lstrip(".")
    return any(host == domain or host.endswith("." + domain) for domain in domains)


def url_host_matches(url, domains):
    try:
        return cookie_hosts_match(urlsplit(url).hostname, domains)
    except ValueError:
        return False


def site_key(raw, domains):
    lowered = raw.casefold()
    for key, aliases in SITE_ALIASES.items():
        if set(aliases) == set(domains) or lowered == key:
            return key
    return domains[0].split(".")[0]


def is_auth_signal(name, key):
    lowered = str(name or "").casefold()
    if lowered in KNOWN_AUTH_COOKIE_NAMES.get(key, set()):
        return True
    if IGNORED_COOKIE_PATTERN.match(lowered):
        return False
    return bool(AUTH_COOKIE_PATTERN.search(lowered))


def inspect_profile(profile, root, domains, key):
    profile_dir = root / profile["directory"]
    cookie_path = profile_dir / "Cookies"
    if not cookie_path.exists():
        cookie_path = profile_dir / "Network/Cookies"
    result = {
        "profile": profile["name"],
        "directory": profile["directory"],
        "profile_account": profile["account"] or None,
        "status": "unknown",
        "matched_domains": list(domains),
        "cookie_count": 0,
        "active_cookie_count": 0,
        "auth_signal_count": 0,
        "history_match_count": 0,
        "recent_history_match_count": 0,
        "recent_auth_page_count": 0,
        "last_site_activity_at": None,
        "last_visited_at": None,
        "last_accessed_at": None,
        "latest_cookie_created_at": None,
        "cookie_store_modified_at": None,
    }
    if profile["use"]:
        result["profile_use"] = profile["use"]
    if not cookie_path.exists():
        result["reason"] = "Cookie store not found"
        return result
    try:
        result["cookie_store_modified_at"] = dt.datetime.fromtimestamp(
            cookie_path.stat().st_mtime, dt.timezone.utc
        ).isoformat().replace("+00:00", "Z")
        db = sqlite3.connect(f"{cookie_path.resolve().as_uri()}?mode=ro&immutable=1", uri=True, timeout=1)
        db.execute("PRAGMA query_only=ON")
        rows = db.execute(
            "SELECT host_key, name, expires_utc, last_access_utc, creation_utc "
            "FROM cookies"
        )
        now = dt.datetime.now(dt.timezone.utc).timestamp()
        latest_access = None
        latest_creation = None
        for host, name, expires, last_access, creation in rows:
            if not cookie_hosts_match(host, domains):
                continue
            result["cookie_count"] += 1
            expires_at = chrome_time(expires)
            expired = bool(expires_at and dt.datetime.fromisoformat(expires_at.replace("Z", "+00:00")).timestamp() < now)
            if not expired:
                result["active_cookie_count"] += 1
                if is_auth_signal(name, key):
                    result["auth_signal_count"] += 1
            access_at = chrome_time(last_access)
            creation_at = chrome_time(creation)
            if access_at and (latest_access is None or access_at > latest_access):
                latest_access = access_at
            if creation_at and (latest_creation is None or creation_at > latest_creation):
                latest_creation = creation_at
        db.close()
        result["last_accessed_at"] = latest_access
        result["latest_cookie_created_at"] = latest_creation
        if result["auth_signal_count"]:
            result["status"] = "likely_logged_in"
        elif result["active_cookie_count"]:
            result["status"] = "possible_login"
    except (OSError, sqlite3.Error) as error:
        result["reason"] = f"Could not read cookie metadata: {type(error).__name__}"
    history_path = profile_dir / "History"
    if history_path.exists():
        try:
            db = sqlite3.connect(f"{history_path.resolve().as_uri()}?mode=ro&immutable=1", uri=True, timeout=0.2)
            db.execute("PRAGMA query_only=ON")
            patterns = [f"%{domain}%" for domain in domains]
            rows = db.execute(
                "SELECT url, last_visit_time FROM urls WHERE "
                + " OR ".join("url LIKE ?" for _ in domains),
                patterns,
            )
            cutoff = dt.datetime.now(dt.timezone.utc).timestamp() - (90 * 24 * 60 * 60)
            latest_visit = None
            for url, last_visit in rows:
                if not url_host_matches(url, domains):
                    continue
                result["history_match_count"] += 1
                visited_at = chrome_time(last_visit)
                if visited_at and (latest_visit is None or visited_at > latest_visit):
                    latest_visit = visited_at
                if visited_at:
                    visited_seconds = dt.datetime.fromisoformat(visited_at.replace("Z", "+00:00")).timestamp()
                    if visited_seconds >= cutoff:
                        result["recent_history_match_count"] += 1
                    if AUTH_PATH_PATTERN.search(urlsplit(url).path or ""):
                        result["recent_auth_page_count"] += 1
            db.close()
            result["last_visited_at"] = latest_visit
        except (OSError, sqlite3.Error):
            result["history_unavailable"] = True
    else:
        result["history_unavailable"] = True
    activity_times = [result["last_visited_at"], result["last_accessed_at"]]
    result["last_site_activity_at"] = max((value for value in activity_times if value), default=None)
    if result["status"] == "unknown" and "reason" not in result:
        if result["active_cookie_count"]:
            result["status"] = "possible_login"
        elif result["recent_history_match_count"]:
            result["status"] = "recently_visited_no_session_signal"
        elif result["history_match_count"]:
            result["status"] = "visited_no_session_signal"
        else:
            result["status"] = "no_login_signal"
    result["metadata_signal_score"] = (
        result["auth_signal_count"] * 1000
        + result["active_cookie_count"] * 10
        + result["recent_history_match_count"]
    )
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--site", required=True)
    parser.add_argument("--profile", action="append", dest="profiles")
    parser.add_argument("--registry", default=str(DEFAULT_PROFILE_REGISTRY))
    parser.add_argument("--user-data-dir", default=None)
    args = parser.parse_args()
    raw, domains = normalize_site(args.site)
    registry = pathlib.Path(args.registry).expanduser()
    profiles = resolve_profiles(args.profiles, read_profiles(registry))
    if not profiles:
        current = os.environ.get("AGENT_CHROME_PROFILE_DIR")
        if not current:
            raise ValueError("No Chrome profile registry was found")
        profiles = [{"directory": current, "name": current, "account": "", "use": ""}]
    key = site_key(raw, domains)
    root = pathlib.Path(args.user_data_dir).expanduser() if args.user_data_dir else chrome_user_data_dir()
    result = {
        "site": key,
        "matched_domains": list(domains),
        "profile_count": len(profiles),
        "profiles": [inspect_profile(profile, root, domains, key) for profile in profiles],
        "interpretation": "Cookie and History metadata are a read-only heuristic; they never validate a live session and never return cookie values, URLs, or credentials. Profiles are not opened.",
    }
    result["comparison_note"] = (
        "Profiles remain in registry order so multiple signed-in accounts are not collapsed into one recommendation. "
        "Compare profile_use, profile_account, status, last_site_activity_at, last_visited_at, and last_accessed_at "
        "against the task context."
    )
    print(json.dumps(result, indent=2, sort_keys=False))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        print(json.dumps({"error": str(error)}))
        raise SystemExit(2)
