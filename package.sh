#!/bin/zsh
# CanvasBar 发布打包脚本：
#   双架构编译（arm64 + x86_64，最低 macOS 13）→ 通用二进制 .app → 签名 → 带源码 zip
# 产物：dist/CanvasBar-<版本>-universal.zip
set -e
cd "$(dirname "$0")"

APP=CanvasBar
VERSION=$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 3.0.0)
DEPLOY=13.0
DIST="$PWD/dist"
NAME="$APP-$VERSION"
STAGE="$PWD/.build/stage-$NAME"
ZIP="$DIST/$APP-$VERSION-universal.zip"
SIGN_ID="${CODESIGN_IDENTITY:--}"

mkdir -p "$DIST" "$PWD/.build"

if [ -e "$STAGE" ]; then /usr/bin/trash "$STAGE" 2>/dev/null || true; fi
if [ -e "$ZIP" ]; then /usr/bin/trash "$ZIP" 2>/dev/null || true; fi
mkdir -p "$STAGE/source" "$STAGE/$APP.app/Contents/MacOS" "$STAGE/$APP.app/Contents/Resources"

BUILD_TMP=$(mktemp -d)
trap '/usr/bin/trash "$BUILD_TMP" 2>/dev/null || true' EXIT

echo "▸ 编译 arm64 …"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx$DEPLOY \
    Sources/CanvasBarCore/*.swift Sources/CanvasBarApp/*.swift \
    -o "$BUILD_TMP/$APP.arm64"

echo "▸ 编译 x86_64 …"
swiftc -O -swift-version 5 -parse-as-library -target x86_64-apple-macosx$DEPLOY \
    Sources/CanvasBarCore/*.swift Sources/CanvasBarApp/*.swift \
    -o "$BUILD_TMP/$APP.x86_64"

lipo -create -output "$STAGE/$APP.app/Contents/MacOS/$APP" "$BUILD_TMP/$APP.arm64" "$BUILD_TMP/$APP.x86_64"

if [ -f AppIcon.icns ]; then
    cp AppIcon.icns "$STAGE/$APP.app/Contents/Resources/AppIcon.icns"
fi

cat > "$STAGE/$APP.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$APP</string>
    <key>CFBundleIdentifier</key><string>local.chester.canvasbar</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleName</key><string>$APP</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>$DEPLOY</string>
    <key>LSUIElement</key><true/>
    <key>NSHumanReadableCopyright</key><string>Chester</string>
</dict>
</plist>
PLIST

codesign --force -s "$SIGN_ID" "$STAGE/$APP.app"
codesign --verify --deep --strict "$STAGE/$APP.app"
echo "▸ 签名校验通过 (identity=$SIGN_ID)"

# 源码随包
cp -R Sources Tests Package.swift "$STAGE/source/"
cp VERSION build.sh package.sh make_dmg.sh AppIcon.icns "$STAGE/source/"
mkdir -p "$STAGE/source/Assets"
cp Assets/* "$STAGE/source/Assets/" 2>/dev/null || true

cat > "$STAGE/README-使用说明.txt" <<TXT
CanvasBar v$VERSION — Canvas 菜单栏同步助手（macOS 通用版）
==============================================================

【v3.0 亮点】
  - 纯原生 URLSession 同步引擎，WKWebView 登录用完即焚，常驻零 WebKit 进程
  - 六源并集抓取（Modules / Announcements / Pages / Files / Assignments / Syllabus）
  - 新增课件自动按来源分目录，已有本地文件纹丝不动
  - 智能护笔记更新：未改过直接覆盖，批注过则另存新版
  - 支持原生 SF Symbols 菜单、单击直开文件（按住 Option 更多操作）、独立偏好设置窗与系统通知

【安装与首次打开】
  1) 将 CanvasBar.app 拖入「应用程序」文件夹。
  2) 第一次打开请右键点 App 图标选择「打开」；如被拦截可到「系统设置 → 隐私与安全性」点「仍要打开」。
TXT

ditto -c -k --keepParent "$STAGE" "$ZIP"
echo "▸ 打包完成：$ZIP"
shasum -a 256 "$ZIP"
