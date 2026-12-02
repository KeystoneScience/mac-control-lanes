#!/bin/bash
set -euo pipefail
unset CDPATH
[[ $# == 1 ]] || { echo 'Usage: smoke.sh <build_dir>' >&2; exit 2; }
out=$(cd -- "$1" && pwd -P)
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
case $(cat "$out/.mcl-build-root") in dev) name='MacControlLanes Dev';; release) name=MacControlLanes;; *) exit 1;; esac
app="$out/$name.app"
plutil -lint "$app/Contents/Info.plist" "$app"/Contents/Library/LaunchAgents/*.plist
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"
dependencies=$(/usr/bin/otool -L "$app/Contents/Helpers/lanesctl")
if ! awk 'NR > 1 && /^\t/ { seen++; if ($0 ~ /\/(AppKit|ScreenCaptureKit|Virtualization)\.framework\//) bad=1 } END { exit (!seen || bad) }' <<< "$dependencies"; then
  echo 'Unexpected lanesctl linkage (no dependencies listed or forbidden GUI/VM framework).' >&2
  exit 1
fi
if [[ $name == MacControlLanes ]]; then "$here/verify-release-code.sh" "$app"; fi
/usr/bin/python3 -IB "$here/bundle.py" smoke "$out" "$app"
