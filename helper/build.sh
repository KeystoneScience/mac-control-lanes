#!/bin/sh
# Build and sign "Lanes Helper.app" using plain swiftc from macOS CommandLineTools.
# Usage: helper/build.sh [OUTPUT_DIR]
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT_DIR="${1:-$HOME/.local/share/mac-control-lanes}"
APP_BUNDLE="$OUT_DIR/Lanes Helper.app"
STAGE_BUNDLE="$OUT_DIR/.Lanes Helper.app.tmp.$$"
BUNDLE_ID="com.mac-control-lanes.helper"

if ! command -v swiftc >/dev/null 2>&1 && ! command -v clang >/dev/null 2>&1; then
    echo "helper/build.sh: neither swiftc nor clang found (install macOS Command Line Tools: xcode-select --install)" >&2
    exit 1
fi

cleanup() {
    rm -rf "$STAGE_BUNDLE"
}
trap cleanup EXIT

mkdir -p -m 700 "$OUT_DIR"
mkdir -p "$STAGE_BUNDLE/Contents/MacOS" "$STAGE_BUNDLE/Contents/Resources"

cp "$SCRIPT_DIR/Info.plist" "$STAGE_BUNDLE/Contents/Info.plist"
if [ -f "$SCRIPT_DIR/AppIcon.icns" ]; then
    cp "$SCRIPT_DIR/AppIcon.icns" "$STAGE_BUNDLE/Contents/Resources/AppIcon.icns"
fi

compile_swift() {
    swiftc \
        -O \
        -parse-as-library \
        -framework AppKit \
        -framework ApplicationServices \
        -framework CoreGraphics \
        -framework Carbon \
        "$@" \
        -o "$STAGE_BUNDLE/Contents/MacOS/LanesHelper" \
        "$SCRIPT_DIR/LanesHelper.swift"
}

compile_objc() {
    clang \
        -O2 \
        -fobjc-arc \
        -framework AppKit \
        -framework ApplicationServices \
        -framework CoreGraphics \
        -framework Carbon \
        -o "$STAGE_BUNDLE/Contents/MacOS/LanesHelper" \
        "$SCRIPT_DIR/LanesHelper.m"
}

BUILT=0
if command -v swiftc >/dev/null 2>&1 && compile_swift 2>/dev/null; then
    BUILT=1
elif command -v clang >/dev/null 2>&1 && [ -f "$SCRIPT_DIR/LanesHelper.m" ] && compile_objc; then
    BUILT=1
fi
if [ "$BUILT" -ne 1 ]; then
    echo "helper/build.sh: failed to compile Lanes Helper" >&2
    exit 1
fi

SIGN_ID="${MCL_HELPER_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application|Apple Development/ { print $2; exit }' || true)
fi
# Local self-signed identity (see README): keeps the Accessibility grant across rebuilds.
if [ -z "$SIGN_ID" ] && security find-identity -p codesigning 2>/dev/null | grep -q '"Mac Control Lanes Local Signing"'; then
    SIGN_ID="Mac Control Lanes Local Signing"
fi

if [ -n "$SIGN_ID" ]; then
    if ! codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$STAGE_BUNDLE" >/dev/null 2>&1; then
        # Usually a locked keychain (e.g. building over SSH). Keep the installed, properly signed app:
        # an ad-hoc replacement would lose its Accessibility grant. The next GUI-session run retries.
        echo "helper/build.sh: signing with \"$SIGN_ID\" failed (keychain locked?); keeping the installed app" >&2
        exit 1
    fi
else
    codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE_BUNDLE" >/dev/null 2>&1
fi

rm -rf "$APP_BUNDLE"
mv "$STAGE_BUNDLE" "$APP_BUNDLE"
echo "$APP_BUNDLE"
