#!/bin/bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: check-previous.sh <candidate.app>' >&2; exit 2; }
: "${GITHUB_REPOSITORY:?}" "${GITHUB_REF_NAME:?}" "${GH_TOKEN:?}"
here=$(cd "$(dirname "$0")" && pwd -P)
work=$(mktemp -d); trap 'rm -rf -- "$work"' EXIT
gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/releases?per_page=100" > "$work/releases.json"
jq -e --arg tag "$GITHUB_REF_NAME" 'all(.[][]; .tag_name != $tag)' "$work/releases.json" >/dev/null || { echo 'Release/draft already exists; reconcile it instead of overwriting.' >&2; exit 1; }
previous=$(jq -r '[.[][] | select(.draft == false and .prerelease == false and (.tag_name|test("^v[0-9]+[.][0-9]+[.][0-9]+$")) and (.tag_name|ltrimstr("v")|split(".")[0]|tonumber) >= 2)] | sort_by(.published_at) | last | .tag_name // ""' "$work/releases.json")
if [[ -z $previous ]]; then
  [[ ${FIRST_V2_TAG:-} == "$GITHUB_REF_NAME" && $GITHUB_REF_NAME == v2.0.0 ]] || { echo 'No prior stable v2: explicit protected v2.0.0 bootstrap approval required.' >&2; exit 1; }
  "$here/verify-release-code.sh" "$1"
  echo 'First-release bootstrap: no prior shipping v2 DR to compare.'
  exit 0
fi
mkdir "$work/assets"
gh release download "$previous" --repo "$GITHUB_REPOSITORY" --dir "$work/assets"
commit=$(git -C "$here" rev-parse --verify "refs/tags/$previous^{commit}")
"$here/check-archive.sh" "$work/assets" "$previous" "$commit" "$work/unpack"
old_build=$(jq -er '.build' "$work/assets/release.json"); build=$(plutil -extract CFBundleVersion raw "$1/Contents/Info.plist")
[[ $build -gt $old_build ]] || { echo 'Build must increase over the previous stable release.' >&2; exit 1; }
/usr/bin/python3 -IB - "$previous" "$GITHUB_REF_NAME" <<'PY'
import sys
version = lambda tag: tuple(map(int, tag[1:].split('.')))
if version(sys.argv[1]) >= version(sys.argv[2]): sys.exit('Stable version must increase')
PY
"$here/verify-release-code.sh" "$1" "$work/unpack/MacControlLanes.app"
