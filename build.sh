#!/bin/bash
set -euo pipefail
unset CDPATH
umask 022

root=$(cd -- "$(dirname -- "$0")" && pwd -P)
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -le 2 ]] || fail 'Usage: ./build.sh [dev|release] [output_dir]'
mode=${1:-dev}
[[ $mode == dev || $mode == release ]] || fail 'Mode must be dev or release.'
arch=$(uname -m)
case $arch in arm64) default_vm=1;; x86_64) default_vm=0;; *) fail "Unsupported architecture: $arch";; esac
vm=${WITH_VM:-$default_vm}
[[ $vm == 0 || ($vm == 1 && $arch == arm64) ]] || fail 'WITH_VM must be 0 or 1; the VM requires arm64.'
version=${VERSION:-2.0.0}
build=${BUILD_NUMBER:-$(cat "$root/packaging/BUILD_NUMBER")}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Expected numeric major.minor.patch VERSION.'
[[ $build =~ ^[1-9][0-9]{0,3}$ ]] || fail 'Expected integer BUILD_NUMBER from 1 to 9999.'
name=MacControlLanes
id=com.mac-control-lanes.app
commit=$(git -C "$root" rev-parse --verify 'HEAD^{commit}')
tree=$(git -C "$root" status --porcelain --untracked-files=normal)
dirty=false; [[ -z $tree ]] || dirty=true
if [[ $mode == release ]]; then
  [[ -n ${SIGNING_IDENTITY:-} && $SIGNING_IDENTITY != - ]] || fail 'Release requires a Developer ID Application SIGNING_IDENTITY; ad-hoc is forbidden.'
  [[ ${TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || fail 'Release requires a ten-character TEAM_ID.'
  [[ $dirty == false ]] || fail 'Release requires a clean Git worktree.'
  config=${CONFIGURATION:-release}
  [[ $config == release ]] || fail 'Release signing requires CONFIGURATION=release.'
  sign=(--sign "$SIGNING_IDENTITY" --timestamp)
  if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then sign+=(--keychain "$SIGNING_KEYCHAIN"); fi
else
  name+=' Dev'; id+=.dev
  config=${CONFIGURATION:-debug}
  sign=(--sign - --timestamp=none)
fi
[[ $config == debug || $config == release ]] || fail 'Expected CONFIGURATION=debug or release.'
audit="$root/scripts/v2/bundle.py"
out=$(/usr/bin/python3 -IB "$audit" output "${2:-$root/out/$mode}" "$mode")
scratch="$out/.swift-scratch"
mkdir "$out/.building" || fail 'Build locked; inspect .building before recovering an interrupted build.'
stage="$out/.building"
trap 'rm -rf -- "$stage"' EXIT
rm -f -- "$out/manifest.json"
mkdir -p "$scratch/tmp" "$scratch/home" "$out/bin"
export TMPDIR="$scratch/tmp/" CLANG_MODULE_CACHE_PATH="$scratch/module-cache" MACOSX_DEPLOYMENT_TARGET=15.0
swift_build() {
  HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" xcrun swift build --package-path "$root" \
    --scratch-path "$scratch" --cache-path "$scratch/cache" --config-path "$scratch/config" \
    --security-path "$scratch/security" --manifest-cache local --configuration "$config" "$@"
}
bin=$(swift_build --show-bin-path)
app="$stage/$name.app"; contents="$app/Contents"; plist="$contents/Info.plist"
helpers="$contents/Helpers"; agent="$contents/Library/LaunchAgents/$id.login.plist"
mkdir -p "$contents/MacOS" "$helpers" "${agent%/*}" "$contents/Resources"
products=(MacControlLanes lanesctl lanes-login)
if [[ $vm == 1 ]]; then products+=(lanes-vm); fi
for product in "${products[@]}"; do
  swift_build --product "$product"
  destination="$helpers/$product"
  if [[ $product == MacControlLanes ]]; then destination="$contents/MacOS/$product"; fi
  install -m 755 "$bin/$product" "$destination"
  /usr/bin/python3 -IB "$audit" clean-rpaths "$destination"
done
install -m 644 "$root/packaging/Info.plist" "$plist"
install -m 644 "$root/packaging/Login.plist" "$agent"
install -m 644 "$root/packaging/AppIcon.icns" "$contents/Resources/AppIcon.icns"
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$build" "$plist"
plutil -replace Label -string "$id.login" "$agent"
plutil -lint "$plist" "$agent" "$root"/packaging/*.entitlements
find "$app" -type d -exec chmod 755 {} +
sign_code() { /usr/bin/codesign --force --options runtime "${sign[@]}" "$@"; }
for product in lanesctl lanes-login; do sign_code --identifier "$id.$product" "$helpers/$product"; done
if [[ $vm == 1 ]]; then sign_code --identifier "$id.lanes-vm" --entitlements "$root/packaging/VM.entitlements" "$helpers/lanes-vm"; fi
sign_code --entitlements "$root/packaging/App.entitlements" "$app"
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"
if [[ $mode == release ]]; then
  WITH_VM="$vm" "$root/scripts/v2/verify-release-code.sh" "$app"
  end_commit=$(git -C "$root" rev-parse HEAD)
  end_tree=$(git -C "$root" status --porcelain --untracked-files=normal)
  [[ $end_commit == "$commit" && -z $end_tree ]] || fail 'Source changed during release build.'
fi
/usr/bin/python3 -IB "$audit" manifest "$app" "$arch" "$vm" "$commit" "$dirty" "$config" "$(xcrun swift --version)" > "$stage/manifest.json"
rm -rf -- "$out/$name.app"
mv -- "$app" "$out/$name.app"
ln -sfn "../$name.app/Contents/Helpers/lanesctl" "$out/bin/lanesctl"
mv -- "$stage/manifest.json" "$out/manifest.json"
printf 'Verified %s\n' "$out/$name.app"
