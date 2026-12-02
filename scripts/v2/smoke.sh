#!/bin/bash
set -euo pipefail
unset CDPATH
[[ $# == 1 ]] || { echo 'Usage: smoke.sh <build_dir>' >&2; exit 2; }
out=$(cd -- "$1" && pwd -P)
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
case $(cat "$out/.mcl-build-root") in dev) name='MacControlLanes Dev';; release) name=MacControlLanes;; *) exit 1;; esac
app="$out/$name.app"
guardian="$app/Contents/Helpers/MCLLockScreenGuardian.app"
authplugin="$app/Contents/Library/Security/MCLAuthorizationPlugin.bundle"
plutil -lint "$app/Contents/Info.plist" "$app"/Contents/Library/LaunchAgents/*.plist "$guardian/Contents/Info.plist" "$authplugin/Contents/Info.plist"
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"
dependencies=$(/usr/bin/otool -L "$app/Contents/Helpers/lanesctl")
if ! awk 'NR > 1 && /^\t/ { seen++; if ($0 ~ /\/(AppKit|ScreenCaptureKit|Virtualization)\.framework\//) bad=1 } END { exit (!seen || bad) }' <<< "$dependencies"; then
  echo 'Unexpected lanesctl linkage (no dependencies listed or forbidden GUI/VM framework).' >&2
  exit 1
fi
plugin_binary="$authplugin/Contents/MacOS/MCLAuthorizationPlugin"
exports=$(/usr/bin/nm -gjU "$plugin_binary")
if [[ $exports != '_AuthorizationPluginCreate' ]]; then
  printf 'Unexpected MCLAuthorizationPlugin exports:\n%s\n' "$exports" >&2
  exit 1
fi
dependencies=$(/usr/bin/otool -L "$plugin_binary")
if ! awk 'NR > 1 && /^\t/ { seen++; if ($0 ~ /(libswift|\/(AppKit|ScreenCaptureKit|Virtualization|SwiftUI)\.framework\/)/) bad=1 } END { exit (!seen || bad) }' <<< "$dependencies"; then
  echo 'Unexpected MCLAuthorizationPlugin linkage (no dependencies listed, Swift runtime, or GUI/VM framework).' >&2
  exit 1
fi
if [[ $name == MacControlLanes ]]; then "$here/verify-release-code.sh" "$app"; fi
# Runs every executable's --self-test in a synthetic HOME, including
# MCLLockScreenGuardian.app/Contents/MacOS/MCLLockScreenGuardian, whose output
# must be valid JSON with exit 0. The full bundle audit (exact plug-in dylib
# allowlist, exports, empty entitlements, identifiers) runs first.
/usr/bin/python3 -IB "$here/bundle.py" smoke "$out" "$app"
