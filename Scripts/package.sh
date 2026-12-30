#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swift build -c release
bin=$(swift build -c release --show-bin-path)
out=$(mktemp -d "$PWD/.build/package.XXXXXX")
app="$out/TestRelay.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out/AppIcon.iconset"
cp "$bin/testrelay" "$app/Contents/MacOS/testrelay"
swift Scripts/Icon.swift "$out/AppIcon.iconset"
iconutil -c icns "$out/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
xcodebuild -project Examples/Probe/DesktopProbe.xcodeproj -scheme DesktopProbe -configuration Release \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$PWD/.build/desktop-probe" -quiet build
mkdir -p "$app/Contents/Helpers"
ditto "$PWD/.build/desktop-probe/Build/Products/Release/DesktopProbe.app" "$app/Contents/Helpers/DesktopProbe.app"
Scripts/build-unit-probe.sh "$app/Contents/PlugIns"
mkdir "$app/Contents/Resources/Probe"
cp -R Examples/Probe/{App,UITests,DesktopProbe.xcodeproj} "$app/Contents/Resources/Probe/"
mkdir "$app/Contents/Resources/Scripts"
cp Scripts/{network,disposable,runner_host,runner_wire,runner_locations,runner_jobs,runner_devices}.py "$app/Contents/Resources/Scripts/"
cp Scripts/{vm_cli,vm_run,vm_setup,prepare_image,ui_image,compact_image,vm_probe,runtime_image,vm_agent,guest_ui}.py \
    Scripts/{VMOverlay,GuestDesktop}.swift "$app/Contents/Resources/Scripts/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>TestRelay</string>
<key>CFBundleDisplayName</key><string>TestRelay</string>
<key>CFBundleIdentifier</key><string>org.testrelay.desktop</string>
<key>CFBundleExecutable</key><string>testrelay</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>0.3.1</string>
<key>CFBundleVersion</key><string>2</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Advertise this Mac as a test runner and discover nearby TestRelay runners you can pair with.</string>
<key>NSBonjourServices</key><array><string>_testrelay._tcp</string></array>
<key>NSDocumentsFolderUsageDescription</key><string>Use Documents/TestRelay/VMs as the default folder for your virtual Macs.</string>
<key>NSScreenCaptureUsageDescription</key><string>Show the new virtual display in its viewer, or share the test display when the worker opts in.</string>
<key>NSAppleEventsUsageDescription</key><string>Run your selected Xcode UI tests in the dedicated testing account.</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --entitlements Scripts/TestRelay.entitlements "$app"
codesign --verify --strict "$app"
echo "$app"
