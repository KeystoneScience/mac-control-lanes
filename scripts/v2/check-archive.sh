#!/bin/bash
set -euo pipefail
[[ $# == 4 ]] || { echo 'Usage: check-archive.sh <assets> <tag> <commit> <new unpack directory>' >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd -P); dist=$(cd "$1" && pwd -P)
tag=$2; commit=$3; dest=$4
"$here/verify-metadata.sh" "$dist" "$tag" "$commit"
zip="$dist/MacControlLanes-${tag#v}.zip"
/usr/bin/python3 -IB - "$zip" <<'PY'
import stat, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    names = set(); size = 0
    for item in archive.infolist():
        parts = item.filename.rstrip('/').split('/')
        if (parts[0] not in ('MacControlLanes.app', '__MACOSX') or any(part in ('', '.', '..') for part in parts)
                or '\\' in item.filename or stat.S_ISLNK(item.external_attr >> 16) or item.filename.casefold() in names):
            sys.exit('Unsafe archive entry')
        names.add(item.filename.casefold()); size += item.file_size
    if size > 1024**3 or len(names) > 512: sys.exit('Invalid bundle archive size')
PY
mkdir -m 700 "$dest"
ditto -x -k "$zip" "$dest"
app="$dest/MacControlLanes.app"
"$here/verify-release-code.sh" "$app"
[[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "${tag#v}" &&
   $(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist") == "$(jq -er .build "$dist/release.json")" ]] || exit 1
xcrun stapler validate "$app"
syspolicy_check distribution "$app"
spctl --assess --type execute --verbose=4 "$app"
