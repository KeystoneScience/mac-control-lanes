#!/bin/bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: smoke.sh <build_dir>' >&2; exit 2; }
out=$(cd "$1" && pwd -P)
here=$(cd "$(dirname "$0")" && pwd -P)
case $(cat "$out/.mcl-build-root") in dev) name='MacControlLanes Dev';; release) name=MacControlLanes;; *) exit 1;; esac
app="$out/$name.app"
plutil -lint "$app/Contents/Info.plist" "$app"/Contents/Library/LaunchAgents/*.plist
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"
if [[ $name == MacControlLanes ]]; then "$here/verify-release-code.sh" "$app"; fi
/usr/bin/python3 -IB "$here/bundle.py" smoke "$out" "$app"
