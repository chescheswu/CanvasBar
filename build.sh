#!/bin/zsh
# CanvasBar 构建脚本：编译 → 打包 .app → 签名（支持 CODESIGN_IDENTITY，默认 ad-hoc）
set -e
cd "$(dirname "$0")"

APP=CanvasBar
VERSION=$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 3.0.0)
BUILD="$PWD/.build"
APPDIR="$BUILD/$APP.app"
SIGN_ID="${CODESIGN_IDENTITY:--}"

[ -e "$APPDIR" ] && /usr/bin/trash "$APPDIR" 2>/dev/null
mkdir -p "$APPDIR/Contents/MacOS" "$APPDIR/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
    Sources/CanvasBarCore/*.swift Sources/CanvasBarApp/*.swift \
    -o "$APPDIR/Contents/MacOS/$APP"

if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$APPDIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APPDIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>CanvasBar</string>
    <key>CFBundleIdentifier</key><string>local.chester.canvasbar</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleName</key><string>CanvasBar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>LSUIElement</key><true/>
    <key>NSHumanReadableCopyright</key><string>Chester</string>
</dict>
</plist>
PLIST

codesign --force -s "$SIGN_ID" "$APPDIR" 2>/dev/null || true

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$APPDIR" >/dev/null 2>&1 || true

echo "Built: $APPDIR (v$VERSION, sign=$SIGN_ID)"
