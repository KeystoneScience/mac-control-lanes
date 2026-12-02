#!/bin/bash
set -euo pipefail
unset CDPATH

[[ $# == 1 || $# == 2 ]] || { echo 'Usage: TEAM_ID=… verify-release-code.sh candidate.app [previous.app]' >&2; exit 2; }
[[ ${TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || { echo 'A trusted ten-character TEAM_ID is required.' >&2; exit 2; }
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
arch=${RELEASE_ARCH:-$(uname -m)}; vm=${WITH_VM:-0}
if [[ -z ${WITH_VM+x} && $arch == arm64 ]]; then vm=1; fi
parts=(. Contents/Helpers/lanesctl Contents/Helpers/lanes-login
  Contents/Helpers/MCLLockScreenGuardian.app Contents/Library/Security/MCLAuthorizationPlugin.bundle)
if [[ $vm == 1 ]]; then parts+=(Contents/Helpers/lanes-vm); fi
identifier() {
  case $1 in
    .) echo com.mac-control-lanes.app;;
    */MCLLockScreenGuardian.app) echo com.mac-control-lanes.app.guardian;;
    */MCLAuthorizationPlugin.bundle) echo com.mac-control-lanes.app.authplugin;;
    *) echo "com.mac-control-lanes.app.${1##*/}";;
  esac
}
for app in "$@"; do
  /usr/bin/python3 -IB "$here/bundle.py" audit "$app" "$arch" "$vm" release
  /usr/bin/codesign --verify --strict --deep --all-architectures "$app"
  if [[ -e "$app/Contents/CodeResources" ]]; then xcrun stapler validate "$app"; fi
  for relative in "${parts[@]}"; do
    item="$app"; id=$(identifier "$relative")
    if [[ $relative != . ]]; then item="$app/$relative"; fi
    policy="anchor apple generic and identifier \"$id\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_ID\""
    /usr/bin/codesign --verify --strict --all-architectures -R "=$policy" "$item"
  done
done
if [[ $# == 2 ]]; then
  work=$(mktemp -d); trap 'rm -rf -- "$work"' EXIT
  requirement() {
    local item=$1 file=$2
    /usr/bin/codesign --display --arch "$arch" -r "$file" "$item" || return 1
    awk '/^(# )?designated => .+/{sub(/^(# )?designated => /, ""); print; count++} END {if(count!=1) exit 1}' "$file"
  }
  for relative in "${parts[@]}"; do
    new=$1; old=$2
    if [[ $relative != . ]]; then new="$1/$relative"; old="$2/$relative"; fi
    old_dr=$(requirement "$old" "$work/${relative##*/}.previous.dr")
    new_dr=$(requirement "$new" "$work/${relative##*/}.candidate.dr")
    /usr/bin/codesign --verify --strict --all-architectures -R "=$old_dr" "$new"
    /usr/bin/codesign --verify --strict --all-architectures -R "=$new_dr" "$old"
    printf '%s (%s)\n  previous: %s\n  candidate: %s\n' "$relative" "$arch" "$old_dr" "$new_dr"
  done
  echo 'Verified bidirectional designated requirements.'
fi
