#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Build in a separate directory so a failed build cannot replace a working app.
mkdir -p .build/modules
stage="$(mktemp -d .build/stage.XXXXXXXX)"
app="$stage/BatteryGuard.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
plutil -lint Info.plist
cp Info.plist "$app/Contents/Info.plist"
install -m 644 Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
if [[ "$#" == 2 && "$1" == --with-batt ]]; then
    install -m 644 "$2" "$app/Contents/Resources/BatteryGuard-batt.pkg"
    install -m 644 .build/batt-input/LICENSE "$app/Contents/Resources/batt-LICENSE.txt"
    install -m 644 .build/batt-input/batt-source.zip "$app/Contents/Resources/batt-source.zip"
elif [[ "$#" != 0 ]]; then
    echo "Use bash build.sh or bash Packaging/build_pkg.sh" >&2
    exit 1
fi
target="$(plutil -extract LSMinimumSystemVersion raw Info.plist)"
identifier="$(plutil -extract CFBundleIdentifier raw Info.plist)"
xcrun swiftc -swift-version 6 -O -module-name BatteryGuard \
    -target "arm64-apple-macosx$target" -module-cache-path "$PWD/.build/modules" \
    Sources/main.swift -o "$app/Contents/MacOS/BatteryGuard"
codesign --force --sign - --identifier "$identifier" "$app"
codesign --verify --strict --deep "$app"
if [[ -e .build/BatteryGuard.app || -L .build/BatteryGuard.app ]]; then
    mv .build/BatteryGuard.app "$stage/previous.app"
fi
if ! mv "$app" .build/BatteryGuard.app; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" .build/BatteryGuard.app; fi
    exit 1
fi
if [[ -d "$stage/previous.app" ]]; then
    printf 'Previous build retained in %s/previous.app\n' "$stage"
else
    rmdir "$stage"
fi
printf 'Built %s/.build/BatteryGuard.app\n' "$PWD"
