#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swift build -c release
bin=$(swift build -c release --show-bin-path)
out=$(mktemp -d "$PWD/.build/package.XXXXXX")
app="$out/Mac Build Tools.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out/AppIcon.iconset"
sparkle="$PWD/.build/artifacts/sparkle/Sparkle"
mkdir -p "$app/Contents/Frameworks"
ditto "$sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE"
cp "$bin/MacBuildTools" "$app/Contents/MacOS/MacBuildTools"
ln -s MacBuildTools "$app/Contents/MacOS/mbt"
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
cp Scripts/{agents,runner_choices,runner_warm,network,disposable,runner_host,runner_wire,runner_locations,runner_jobs,runner_records,runner_options,runner_mirror,runner_pictures,simulator}.py "$app/Contents/Resources/Scripts/"
cp -R Scripts/device-helper "$app/Contents/Resources/Scripts/"
cp Scripts/{vm_cli,vm_run,vm_setup,prepare_image,ui_image,compact_image,vm_probe,runtime_image,vm_agent,guest_ui}.py \
    Scripts/{VMOverlay,GuestDesktop}.swift "$app/Contents/Resources/Scripts/"
# Every module the copied scripts load has to be among them.
/usr/bin/python3 -IB "$app/Contents/Resources/Scripts/network.py" --help > /dev/null
/usr/bin/python3 -IBc 'import sys; sys.path.insert(0, sys.argv[1]); import runner_host' "$app/Contents/Resources/Scripts"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Mac Build Tools</string>
<key>CFBundleDisplayName</key><string>Mac Build Tools</string>
<key>CFBundleIdentifier</key><string>com.alexcding.macbuildtools</string>
<key>CFBundleExecutable</key><string>MacBuildTools</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>0.3.12</string>
<key>CFBundleVersion</key><string>13</string>
<key>SUPublicEDKey</key><string>s1sIo61wu5u5Nt5Uh4lZ+U9agpNBNxGNrj/bUyMYyAQ=</string>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>com.alexcding.macbuildtools</string>
<key>CFBundleURLSchemes</key><array><string>mac-build-tools</string></array></dict></array>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Advertise this Mac as a test runner and discover nearby Mac Build Tools runners you can pair with.</string>
<key>NSBonjourServices</key><array><string>_macbuildtools._tcp</string></array>
<key>NSDocumentsFolderUsageDescription</key><string>Read the projects you run and the VM images you keep there.</string>
<key>NSScreenCaptureUsageDescription</key><string>Show the new virtual display in its viewer, or share the test display when the worker opts in.</string>
<key>NSAppleEventsUsageDescription</key><string>Run your selected Xcode UI tests in the dedicated testing account.</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --entitlements Scripts/MacBuildTools.entitlements "$app"
codesign --verify --strict "$app"
echo "$app"
