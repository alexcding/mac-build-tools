#!/bin/bash
# Build and verify a one-release feed next to the final, stapled application ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 4 ]] || exit 2
out=$1
version=$2
build=$3
minimum=$4
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $build =~ ^[1-9][0-9]*$ && $minimum =~ ^[0-9]+\.[0-9]+$ ]]
signer=.build/artifacts/sparkle/Sparkle/bin/sign_update
key=(--account org.testrelay.desktop)
if [[ -n ${SPARKLE_KEY_FILE:-} ]]; then key=(--ed-key-file "$SPARKLE_KEY_FILE"); fi
archive=MacBuildTools-$version.zip
signature=$("$signer" "${key[@]}" -p "$out/$archive")
"$signer" "${key[@]}" --verify "$out/$archive" "$signature"
size=$(stat -f%z "$out/$archive")
tmp=$(mktemp -d "$out/.appcast.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
feed=$tmp/appcast.xml
cat > "$feed" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Mac Build Tools</title>
    <item>
      <title>Mac Build Tools $version</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %T +0000')</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/alexcding/mac-build-tools/releases/download/v$version/$archive"
        length="$size" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
"$signer" "${key[@]}" "$feed"
"$signer" "${key[@]}" --verify "$feed"
mv "$feed" "$out/appcast.xml"
