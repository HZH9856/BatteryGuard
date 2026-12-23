#!/bin/bash
# Build both the full offline installer and the optional in-app service installer.
set -euo pipefail
cd "$(dirname "$0")/.."
export COPYFILE_DISABLE=1
python3 -B Packaging/prepare_batt.py
src="$PWD/.build/batt-input"
version="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
minimum="$(plutil -extract LSMinimumSystemVersion raw Info.plist)"
stage="$(mktemp -d "$PWD/.build/pkg.XXXXXXXX")"
mkdir -p "$stage/scripts" "$stage/resources" "$stage/apps"
codesign --verify --strict "$src/batt"
bash -n Packaging/postinstall
plutil -lint Packaging/service.plist
install -m 755 "$src/batt" Packaging/postinstall "$stage/scripts/"
install -m 644 Packaging/service.plist "$stage/scripts/"
install -m 644 Packaging/welcome.html "$stage/resources/"
pkgbuild --nopayload --identifier com.local.batteryguard.batt --version "$version" \
    --scripts "$stage/scripts" "$stage/service.pkg"

product() {
    local lines="" app="" choice="false"
    if [[ "$1" == full ]]; then
        lines='<line choice="app"/>'
        app='<choice id="app" title="BatteryGuard" enabled="false" start_selected="true"><pkg-ref id="com.local.batteryguard.app"/></choice>
    <pkg-ref id="com.local.batteryguard.app">app.pkg</pkg-ref>'
        choice="true"
    fi
    cat > "$stage/$1.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>BatteryGuard $version</title>
    <welcome file="welcome.html" mime-type="text/html"/>
    <options customize="allow" require-scripts="false" hostArchitectures="arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check><allowed-os-versions><os-version min="$minimum"/></allowed-os-versions></volume-check>
    <choices-outline>$lines<line choice="service"/></choices-outline>
    $app
    <choice id="service" title="供电组件 · batt 0.10.0" description="管理员授权后随系统启动。已有服务会继续沿用。" start_selected="true" enabled="$choice">
        <pkg-ref id="com.local.batteryguard.batt"/>
    </choice>
    <pkg-ref id="com.local.batteryguard.batt">service.pkg</pkg-ref>
</installer-gui-script>
XML
    productbuild --distribution "$stage/$1.xml" --package-path "$stage" \
        --resources "$stage/resources" "$2"
}
product service "$stage/BatteryGuard-batt.pkg"
bash build.sh --with-batt "$stage/BatteryGuard-batt.pkg"
ditto --norsrc --noextattr --noacl .build/BatteryGuard.app "$stage/apps/BatteryGuard.app"
# Avoid relocating the current app over a separate archive or a Desktop copy.
pkgbuild --analyze --root "$stage/apps" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool false "$stage/components.plist"
plutil -replace 0.BundleOverwriteAction -string upgrade "$stage/components.plist"
pkgbuild --root "$stage/apps" --component-plist "$stage/components.plist" \
    --install-location /Applications --identifier com.local.batteryguard.app \
    --version "$version" "$stage/app.pkg"
product full "$stage/BatteryGuard-$version.pkg"
mv "$stage/BatteryGuard-$version.pkg" ".build/BatteryGuard-$version.pkg"
printf 'Built %s/.build/BatteryGuard-%s.pkg\n' "$PWD" "$version"
