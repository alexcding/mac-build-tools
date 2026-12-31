#!/bin/bash
# Package an existing Mac Build Tools.app into a new distribution directory.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 3 && ( $1 == --local || $1 == --sign ) ]] || {
  echo "Usage: Scripts/release.sh --local|--sign '/path/to/Mac Build Tools.app' /new/output" >&2
  exit 2
}
mode=$1
source_app=$2
version=$(plutil -extract CFBundleShortVersionString raw "$source_app/Contents/Info.plist")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ $(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist") == com.alexcding.macbuildtools ]]
[[ $(lipo -archs "$source_app/Contents/MacOS/MacBuildTools") == arm64 ]]
if [[ $mode == --sign ]]; then
  # The same dedicated Keychain entry signs the ZIP and the feed.
  unset SPARKLE_KEY_FILE
  public_key=$(.build/artifacts/sparkle/Sparkle/bin/generate_keys --account org.testrelay.desktop -p)
  if [[ "$public_key" != "$(plutil -extract SUPublicEDKey raw "$source_app/Contents/Info.plist")" ]]; then
    echo "Sparkle Keychain account org.testrelay.desktop does not match the packaged public key." >&2
    exit 1
  fi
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
app="$tmp/image/Mac Build Tools.app"
ditto "$source_app" "$app"
cp LICENSE "$app/Contents/Resources/"
# SwiftPM keeps local build paths in its debug symbols. Strip only the staged copy.
for binary in Contents/MacOS/MacBuildTools Contents/Helpers/DesktopProbe.app/Contents/MacOS/DesktopProbe; do
  codesign --remove-signature "$app/$binary"
  strip -S -x "$app/$binary"
done
name=MacBuildTools-$version
zip="$out/$name.zip"
dmg="$out/$name.dmg"
sign=(-s -)
kind=local-ad-hoc
if [[ $mode == --sign ]]; then
  info="$app/Contents/Info.plist"
  plutil -insert SUFeedURL -string https://github.com/alexcding/mac-build-tools/releases/latest/download/appcast.xml "$info"
  plutil -insert SUScheduledCheckInterval -integer 3600 "$info"
  for setting in SUEnableAutomaticChecks SUAutomaticallyUpdate SUVerifyUpdateBeforeExtraction SURequireSignedFeed; do
    plutil -insert "$setting" -bool YES "$info"
  done
  kind=developer-id-notarized
  sign=(-s "$SIGNING_IDENTITY" --timestamp --options runtime)
fi
notarize() {
  if ! xcrun notarytool submit "$1" "${auth[@]}" --wait --verbose --output-format plist > "$tmp/status.plist" 2> "$tmp/notary.log"; then
    # Its own checks of the file, and how the file starts and ends. The rest of that log may hold a token.
    grep -E "PREFLIGHT|^Error" "$tmp/notary.log" >&2 || true
    ls -l "$1" >&2
    head -c 16 "$1" | xxd >&2
    tail -c 512 "$1" | xxd >&2
    df -h "$tmp" >&2
    [[ $1 != *.dmg ]] || hdiutil verify "$1" >&2 || true
    return 1
  fi
  plutil -p "$tmp/status.plist"
  [[ $(plutil -extract status raw "$tmp/status.plist") == Accepted ]]
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}
if [[ $mode == --sign ]]; then
  framework="$app/Contents/Frameworks/Sparkle.framework"
  for helper in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app; do
    codesign -f "${sign[@]}" "$framework/Versions/B/$helper"
  done
  codesign -f "${sign[@]}" "$framework"
fi
for bundle in Helpers/DesktopProbe.app PlugIns/ProbeFormTests.xctest; do
  codesign -f "${sign[@]}" "$app/Contents/$bundle"
done
codesign -f "${sign[@]}" --entitlements Scripts/MacBuildTools.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ $mode == --sign ]]; then
  ditto -c -k --keepParent "$app" "$tmp/submit.zip"
  notarize "$tmp/submit.zip" "$app"
  spctl --assess --type execute -v "$app"
fi
ditto -c -k --keepParent "$app" "$zip"
ln -s /Applications "$tmp/image/Applications"
# hdiutil has written images without a partition table and reported success, so each is checked before it is signed.
made=
for tool in ${IMAGE_TOOLS:-hdiutil hdiutil diskutil}; do
  rm -f "$dmg"
  if [[ $tool == hdiutil ]]; then
    hdiutil create -quiet -volname "Mac Build Tools" -srcfolder "$tmp/image" -format UDZO -fs HFS+ "$dmg" || continue
  else
    diskutil image create from --format UDZO --volumeName "Mac Build Tools" "$tmp/image" "$dmg" > /dev/null 2>&1 || continue
  fi
  if hdiutil verify -quiet "$dmg"; then made=$tool; break; fi
  echo "$tool made a disk image that can't be read." >&2
done
[[ -n $made ]] || { echo "No readable disk image could be made on this Mac." >&2; exit 1; }
echo "Disk image made with $made."
if [[ $mode == --sign ]]; then
  codesign -s "$SIGNING_IDENTITY" --timestamp "$dmg"
  notarize "$dmg" "$dmg"
  codesign --verify --strict "$dmg"
fi
hdiutil verify -quiet "$dmg"
ditto -x -k "$zip" "$tmp/check"
codesign --verify --deep --strict "$tmp/check/Mac Build Tools.app"
cli="$tmp/check/Mac Build Tools.app/Contents/MacOS/MacBuildTools"
"$cli" --help > /dev/null
"$tmp/check/Mac Build Tools.app/Contents/MacOS/mbt" --help > /dev/null
"$cli" locations --help > /dev/null
if LC_ALL=C grep -aFrq "$HOME/" "$tmp/check/Mac Build Tools.app"; then
  echo "Home directory path found in release bundle" >&2
  exit 1
fi
assets=("$name.dmg" "$name.zip")
if [[ $mode == --sign ]]; then
  Scripts/appcast.sh "$out" "$version" "$(plutil -extract CFBundleVersion raw "$info")" "$(plutil -extract LSMinimumSystemVersion raw "$info")"
  assets+=(appcast.xml)
fi
cd "$out"
shasum -a 256 "${assets[@]}" > SHA256SUMS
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
