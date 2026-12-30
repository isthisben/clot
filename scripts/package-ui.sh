#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
ROOT=$(pwd)
mode=${1:-app}
app="$ROOT/dist/Clot Recorder.app"
dmg="$ROOT/dist/Clot Recorder.dmg"

build_app() {
    [ -x dist/clot-ui ] || { echo 'missing dist/clot-ui (run make interface)' >&2; exit 1; }
    [ -x dist/clot ] || { echo 'missing dist/clot (run make release)' >&2; exit 1; }
    [ -f interface/logo.png ] || { echo 'missing interface/logo.png' >&2; exit 1; }
    mkdir -p .build dist
    stage=$(mktemp -d "$ROOT/.build/ui-app.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    bundle="$stage/Clot Recorder.app"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    iconset="$stage/AppIcon.iconset"
    mkdir -p "$iconset"
    make_icon() {
        sips -z "$2" "$2" interface/logo.png --out "$iconset/$1" >/dev/null
    }
    make_icon icon_16x16.png 16
    make_icon icon_16x16@2x.png 32
    make_icon icon_32x32.png 32
    make_icon icon_32x32@2x.png 64
    make_icon icon_128x128.png 128
    make_icon icon_128x128@2x.png 256
    make_icon icon_256x256.png 256
    make_icon icon_256x256@2x.png 512
    make_icon icon_512x512.png 512
    make_icon icon_512x512@2x.png 1024
    iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/AppIcon.icns"
    cp dist/clot-ui "$bundle/Contents/MacOS/clot-ui"
    cp dist/clot "$bundle/Contents/MacOS/clot"
    chmod 755 "$bundle/Contents/MacOS/clot-ui" "$bundle/Contents/MacOS/clot"
    cp LICENSE "$bundle/Contents/Resources/LICENSE"
    cp -R licenses "$bundle/Contents/Resources/licenses"
    cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Clot Recorder</string>
    <key>CFBundleExecutable</key>
    <string>clot-ui</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.isthisben.clot.recorder</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Clot Recorder</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>CFBundleVersion</key>
    <string>0.3.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.video</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Record the default microphone in a local MP4 when mic or both is selected.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST
    plutil -lint "$bundle/Contents/Info.plist" >/dev/null
    codesign --force --deep --sign - "$bundle" >/dev/null
    codesign --verify --deep --strict "$bundle"
    rm -rf "$app"
    mv "$bundle" "$app"
    rm -rf "$stage"
    trap - EXIT
}

build_dmg() {
    [ -d "$app" ] || build_app
    stage=$(mktemp -d "$ROOT/.build/ui-dmg.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    cp -R "$app" "$stage/"
    ln -s /Applications "$stage/Applications"
    hdiutil create -volname "Clot Recorder" -srcfolder "$stage" -ov -format UDZO "$dmg" >/dev/null
    rm -rf "$stage"
    trap - EXIT
    (cd dist && shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256")
    echo "dist/Clot Recorder.dmg  $(du -h "$dmg" | cut -f1)  ·  drag Clot Recorder.app to Applications"
}

case "$mode" in
    app) build_app ;;
    dmg) build_dmg ;;
    *) echo "usage: $0 [app|dmg]" >&2; exit 2 ;;
esac
