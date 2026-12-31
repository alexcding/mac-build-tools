#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
bundle="$1/ProbeFormTests.xctest"
mkdir -p "$bundle/Contents/MacOS"
developer="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ProbeFormTests</string>
<key>CFBundleIdentifier</key><string>com.alexcding.macbuildtools.probe.unit-tests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
</dict></plist>
PLIST
# A hostless test bundle. Keep XCTest out of the viewer and the sample app.
xcrun swiftc -module-name ProbeFormTests -parse-as-library -emit-executable -Xlinker -bundle \
    -target "$(uname -m)-apple-macosx14.0" -D MBT_UNIT_TESTS \
    -F "$developer/Library/Frameworks" -I "$developer/usr/lib" -L "$developer/usr/lib" \
    -Xlinker -rpath -Xlinker "$developer/Library/Frameworks" \
    -Xlinker -rpath -Xlinker "$developer/usr/lib" \
    Sources/MacBuildToolsKit/OffscreenView.swift Examples/Probe/App/Probe.swift \
    Examples/Probe/UnitTests/ProbeFormTests.swift -o "$bundle/Contents/MacOS/ProbeFormTests"
codesign --force --sign - "$bundle"
