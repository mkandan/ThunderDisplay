#!/bin/zsh
# usage: ./build.sh host|client   -> build/ThunderDisplay[ Host].app
set -e; cd ${0:a:h}; role=$1; [[ $role == host || $role == client ]] || { echo "usage: build.sh host|client"; exit 1; }
[[ $role == host ]] && name="ThunderDisplay Host" || name="ThunderDisplay"
xcrun --show-sdk-path >/dev/null 2>&1 && xcrun swiftc --version >/dev/null 2>&1 || export DEVELOPER_DIR=/Library/Developer/CommandLineTools
app="build/$name.app"; rm -rf "$app"; mkdir -p "$app/Contents/MacOS"
# App icon: Resources/AppIcon.icon is the Icon Composer source; Assets.car and AppIcon.icns are compiled from it with
# xcrun actool Resources/AppIcon.icon --compile Resources --platform macosx --minimum-deployment-target 15.0 --app-icon AppIcon --output-partial-info-plist /dev/null
mkdir -p "$app/Contents/Resources"; cp Resources/Assets.car Resources/AppIcon.icns "$app/Contents/Resources/"
xcrun swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx15.0 -import-objc-header Sources/Bridge.h Sources/*.swift -o "$app/Contents/MacOS/ThunderDisplay"
[[ $role == host ]] && ui="<key>LSUIElement</key><true/>" || ui=""
cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ThunderDisplay</string><key>CFBundleIdentifier</key><string>local.thunderdisplay.$role</string><key>CFBundleName</key><string>$name</string>
<key>CFBundleIconFile</key><string>AppIcon</string><key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string><key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/><key>TDRole</key><string>$role</string>$ui
<key>NSLocalNetworkUsageDescription</key><string>Connects to your other Mac over the Thunderbolt cable.</string></dict></plist>
P
# A stable certificate keeps macOS permissions valid across rebuilds.
id=$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/{print $2; exit}')
codesign --force --timestamp=none --sign "${id:--}" "$app" && echo "built $app (signed: ${id:+certificate}${id:-ad hoc})" | sed -E 's/[0-9A-F]{40}//'
