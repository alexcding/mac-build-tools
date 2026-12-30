#!/bin/bash
# Package an existing TestRelay.app into a new distribution directory.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 3 && ( $1 == --local || $1 == --sign ) ]] || {
  echo "Usage: Scripts/release.sh --local|--sign /path/to/TestRelay.app /new/output" >&2
  exit 2
}
mode=$1
source_app=$2
version=$(plutil -extract CFBundleShortVersionString raw "$source_app/Contents/Info.plist")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ $(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist") == org.testrelay.desktop ]]
[[ $(lipo -archs "$source_app/Contents/MacOS/testrelay") == arm64 ]]
if [[ $mode == --sign ]]; then
  [[ ${SIGNING_IDENTITY:?} == "Developer ID Application: "* ]]
  if [[ -n ${NOTARY_PROFILE:-} ]]; then
    auth=(--keychain-profile "$NOTARY_PROFILE")
  else
    auth=(--key "${NOTARY_KEY:?}" --key-id "${API_KEY_ID:?}" --issuer "${API_ISSUER_ID:?}")
  fi
fi
mkdir "$3"
out=$(cd "$3" && pwd)
tmp=$(mktemp -d "$out/.package.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/image"
app="$tmp/image/TestRelay.app"
ditto "$source_app" "$app"
cp LICENSE "$app/Contents/Resources/"
# SwiftPM keeps local build paths in its debug symbols. Strip only the staged copy.
for binary in Contents/MacOS/testrelay Contents/Helpers/DesktopProbe.app/Contents/MacOS/DesktopProbe; do
  codesign --remove-signature "$app/$binary"
  strip -S -x "$app/$binary"
done
name=TestRelay-$version
zip="$out/$name.zip"
dmg="$out/$name.dmg"
sign=(-s -)
kind=local-ad-hoc
if [[ $mode == --sign ]]; then
  kind=developer-id-notarized
  sign=(-s "$SIGNING_IDENTITY" --timestamp --options runtime)
fi
notarize() {
  xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format plist > "$tmp/status.plist"
  plutil -p "$tmp/status.plist"
  [[ $(plutil -extract status raw "$tmp/status.plist") == Accepted ]]
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}
for bundle in Helpers/DesktopProbe.app PlugIns/ProbeFormTests.xctest; do
  codesign -f "${sign[@]}" "$app/Contents/$bundle"
done
codesign -f "${sign[@]}" --entitlements Scripts/TestRelay.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ $mode == --sign ]]; then
  ditto -c -k --keepParent "$app" "$tmp/submit.zip"
  notarize "$tmp/submit.zip" "$app"
  spctl --assess --type execute -v "$app"
fi
ditto -c -k --keepParent "$app" "$zip"
ln -s /Applications "$tmp/image/Applications"
hdiutil create -quiet -volname TestRelay -srcfolder "$tmp/image" -format UDZO -fs HFS+ "$dmg"
if [[ $mode == --sign ]]; then
  codesign -s "$SIGNING_IDENTITY" --timestamp "$dmg"
  notarize "$dmg" "$dmg"
  codesign --verify --strict "$dmg"
fi
hdiutil verify -quiet "$dmg"
ditto -x -k "$zip" "$tmp/check"
codesign --verify --deep --strict "$tmp/check/TestRelay.app"
cli="$tmp/check/TestRelay.app/Contents/MacOS/testrelay"
"$cli" --help > /dev/null
"$cli" locations --help > /dev/null
if LC_ALL=C grep -aFrq "$HOME/" "$tmp/check/TestRelay.app"; then
  echo "Home directory path found in release bundle" >&2
  exit 1
fi
cd "$out"
shasum -a 256 "$name.dmg" "$name.zip" > SHA256SUMS
/usr/bin/python3 -I - "$version" "$kind" <<'PY'
import json, sys
from pathlib import Path
files = {}
for line in Path('SHA256SUMS').read_text().splitlines():
    digest, name = line.split()
    files[name] = dict(sha256=digest, size=Path(name).stat().st_size)
Path('release.json').write_text(json.dumps(dict(version=sys.argv[1], distribution=sys.argv[2],
    architecture='arm64', files=files), indent=2) + '\n')
PY
shasum -a 256 -c SHA256SUMS
