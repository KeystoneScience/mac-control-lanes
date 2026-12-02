#!/bin/bash
set -euo pipefail
unset CDPATH
umask 077

[[ $# == 1 ]] || { echo 'Usage: notarize.sh <release_build_dir>' >&2; exit 2; }
: "${ASC_KEY_FILE:?Path to ASC team API .p8 key required}" "${ASC_KEY_ID:?ASC team key ID required}" "${ASC_ISSUER_ID:?ASC issuer required}" "${TEAM_ID:?Developer team required}"
[[ -f "$ASC_KEY_FILE" && -s "$ASC_KEY_FILE" ]] || { echo 'ASC key is missing or empty.' >&2; exit 2; }
out=$(cd -- "$1" && pwd -P); here=$(cd -- "$(dirname -- "$0")" && pwd -P)
[[ $(cat "$out/.mcl-build-root") == release && ! -e "$out/dist" && ! -L "$out/dist" ]] || { echo 'Expected a release build without existing dist.' >&2; exit 1; }
source_app="$out/MacControlLanes.app"; record="$out/manifest.json"
commit=$(git -C "$here" rev-parse 'HEAD^{commit}')
version=$(plutil -extract CFBundleShortVersionString raw "$source_app/Contents/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$source_app/Contents/Info.plist")
jq -e --arg commit "$commit" --arg version "$version" --arg build "$build" \
  '.schema == 1 and .mode == "release" and .configuration == "release" and .dirty == false and .commit == $commit and .version == $version and .build == ($build|tonumber)' "$record" >/dev/null
/usr/bin/python3 -IB "$here/bundle.py" check-manifest "$out" "$source_app"
"$here/verify-release-code.sh" "$source_app"
work=$(mktemp -d "$out/.notarize.XXXXXX"); trap 'rm -rf -- "$work"' EXIT
evidence="$out/notary-evidence"
mkdir -m 700 "$evidence" || { echo 'Prior notarization attempt: reconcile its submission before retrying from a fresh build.' >&2; exit 1; }
printf 'Notary evidence: %s\n' "$evidence"
auth=(--key "$ASC_KEY_FILE" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
app="$work/MacControlLanes.app"; dist="$work/dist"; mkdir "$dist"
ditto "$source_app" "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/submit.zip"
shasum -a 256 "$work/submit.zip" > "$evidence/submission.sha256"
result="$evidence/submission.json"; log="$evidence/notary-log.json"; rc=0
xcrun notarytool submit "$work/submit.zip" "${auth[@]}" --wait --timeout 45m --output-format json > "$result" || rc=$?
job=$(jq -er '.id | select(test("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$"))' "$result") || {
  echo 'No confirmed submission ID. Reconcile notarytool history before retrying.' >&2; exit 1;
}
printf 'Notary submission: %s\n' "$job"
xcrun notarytool log "$job" "${auth[@]}" "$log"
[[ $rc == 0 && $(jq -er .status "$result") == Accepted ]] || { echo 'Notarization did not finish Accepted.' >&2; exit 1; }
jq -e --arg job "$job" '.status == "Accepted" and (.jobId|ascii_downcase) == ($job|ascii_downcase) and has("issues") and ((.issues // []) | all(.severity == "info"))' "$log" >/dev/null || {
  echo 'Notary log did not pass review; inspect the retained evidence.' >&2; exit 1;
}
xcrun stapler staple "$app"
if [[ -f "$app/Contents/CodeResources" ]]; then chmod 644 "$app/Contents/CodeResources"; fi
xcrun stapler validate "$app"
archive="MacControlLanes-$version.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$dist/$archive"
mkdir "$work/unpack"; ditto -x -k "$dist/$archive" "$work/unpack"
final="$work/unpack/MacControlLanes.app"
"$here/verify-release-code.sh" "$final"
xcrun stapler validate "$final"
syspolicy_check distribution "$final"
spctl --assess --type execute --verbose=4 "$final"
(cd "$dist" && shasum -a 256 "$archive" > SHA256SUMS)
jq -n --arg tag "v$version" --arg version "$version" --arg commit "$commit" --arg team "$TEAM_ID" --arg asset "$archive" \
  --arg hash "$(awk '{print $1}' "$dist/SHA256SUMS")" --arg job "$job" --arg arch "$(uname -m)" \
  --argjson bytes "$(stat -f %z "$dist/$archive")" --argjson build "$build" \
  '{schema:1,channel:"stable",bundleID:"com.mac-control-lanes.app",team:$team,tag:$tag,version:$version,commit:$commit,build:$build,arch:$arch,asset:$asset,bytes:$bytes,sha256:$hash,notaryID:$job}' > "$dist/release.json"
mv "$dist" "$out/dist"
echo "Stapled, repacked, and verified $out/dist/$archive (manifest not yet signed)."
