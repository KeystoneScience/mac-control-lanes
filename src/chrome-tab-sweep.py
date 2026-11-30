#!/usr/bin/env python3
"""Close stale Playwright Extension connect pages without opening a relay."""
import argparse
import json
import os
import socket
import subprocess
import sys
from urllib.parse import parse_qs, unquote, urlparse


EXTENSION_ID = "mmlmfjhmonkocbjadbfplnigmagldckm"
CONNECT_PREFIX = f"chrome-extension://{EXTENSION_ID}/connect.html"
LIST_SCRIPT = r'''
on run argv
  set extensionId to item 1 of argv
  if application "Google Chrome" is not running then return ""
  tell application "Google Chrome"
    set rows to {}
    repeat with windowIndex from 1 to count windows
      set currentWindow to window windowIndex
      repeat with tabIndex from 1 to count tabs of currentWindow
        set currentTab to tab tabIndex of currentWindow
        set tabUrl to URL of currentTab as text
        if tabUrl starts with ("chrome-extension://" & extensionId & "/connect.html") then
          set tabTitle to title of currentTab as text
          set end of rows to ((id of currentWindow) as text) & "|" & ((id of currentTab) as text) & "|" & tabUrl & "|" & tabTitle
        end if
      end repeat
    end repeat
    set oldDelimiters to AppleScript's text item delimiters
    set AppleScript's text item delimiters to linefeed
    set output to rows as text
    set AppleScript's text item delimiters to oldDelimiters
    return output
  end tell
end run
'''
CLOSE_SCRIPT = r'''
on run argv
  if application "Google Chrome" is not running then return ""
  set expected to system attribute "MCL_EXPECTED_PAGE"
  tell application "Google Chrome"
    set w to window id ((item 1 of argv) as integer)
    set t to tab id ((item 2 of argv) as integer) of w
    if URL of t is expected then
      close t
      return "closed"
    end if
  end tell
end run
'''


def run_osascript(script, *arguments, expected=""):
    try:
        completed = subprocess.run(
            ["/usr/bin/osascript", "-", *arguments],
            env=dict(os.environ, MCL_EXPECTED_PAGE=expected),
            input=script,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        return None, str(error)
    if completed.returncode:
        return None, f"osascript exited {completed.returncode}"
    return completed.stdout.strip(), None


def list_connect_pages():
    output, error = run_osascript(LIST_SCRIPT, EXTENSION_ID)
    if error:
        return [], error
    pages = []
    for line in output.splitlines():
        parts = line.split("|", 3)
        if len(parts) != 4:
            continue
        window_index, tab_index, url, title = parts
        try:
            pages.append({
                "window": int(window_index),
                "tab": int(tab_index),
                "url": url,
                "title": title,
            })
        except ValueError:
            continue
    return pages, None


def relay_is_alive(relay_url):
    try:
        parsed = urlparse(relay_url)
        if parsed.scheme not in {"ws", "wss"} or parsed.hostname not in {"127.0.0.1", "::1", "localhost"} or not parsed.port:
            return None
        with socket.create_connection((parsed.hostname, parsed.port), timeout=0.35):
            return True
    except ConnectionRefusedError:
        return False
    except (OSError, ValueError):
        return None


def stale_reason(page):
    query = parse_qs(urlparse(page["url"]).query)
    relay_values = query.get("mcpRelayUrl", [])
    if not relay_values:
        return None
    alive = relay_is_alive(unquote(relay_values[0]))
    if alive is False:
        return "dead-relay"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--close", action="store_true", help="close confirmed dead relay pages")
    args = parser.parse_args()
    if sys.platform != "darwin":
        print(json.dumps({"closed": 0, "inspected": 0, "skipped": "macOS only"}))
        return 0

    pages, error = list_connect_pages()
    if error:
        print(json.dumps({"closed": 0, "inspected": 0, "error": error}))
        return 1

    stale = []
    for page in pages:
        reason = stale_reason(page)
        if reason:
            page["reason"] = reason
            stale.append(page)

    closed = []
    for page in stale if args.close else []:
        if not stale_reason(page):
            continue
        answer, _ = run_osascript(CLOSE_SCRIPT, str(page["window"]), str(page["tab"]), expected=page["url"])
        if answer == "closed":
            closed.append({"window": page["window"], "tab": page["tab"], "reason": page["reason"]})

    print(json.dumps({
        "closed": len(closed),
        "inspected": len(pages),
        "stale": len(stale),
        "closedPages": closed,
    }))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
