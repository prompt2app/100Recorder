#!/bin/bash
# 构建 100Recorder.app 并打包 DMG：./scripts/build.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
# 目录名带 .noindex：不被聚焦索引，启动台/应用程序列表里不会多出一个 100Recorder
DIST="${RECORDER_DIST_DIR:-$ROOT/dist.noindex}"
APP="$DIST/100Recorder.app"
# 默认用本机自签名证书「Recorder Local Signing」：签名固定，重新打包后屏幕录制授权不会失效。
# 不能用 Apple Development 证书（会被系统当成恶意软件拦截）；对外分发需换 Developer ID 证书并公证
IDENTITY="${SIGN_IDENTITY:-Recorder Local Signing}"

swift build -c release
BIN=$(swift build -c release --show-bin-path)/Recorder

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Recorder"
cp scripts/Info.plist "$APP/Contents/Info.plist"

# 图标
ICONSET="$DIST/AppIcon.iconset"
rm -rf "$ICONSET"
swift scripts/make_icon.swift "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

# LAME（LGPL，动态链接并随包附带）
LAME=$(otool -L "$APP/Contents/MacOS/Recorder" | awk '/libmp3lame/{print $1}')
cp -L /opt/homebrew/lib/libmp3lame.0.dylib "$APP/Contents/Frameworks/"
chmod u+w "$APP/Contents/Frameworks/libmp3lame.0.dylib"
install_name_tool -id @rpath/libmp3lame.0.dylib "$APP/Contents/Frameworks/libmp3lame.0.dylib"
install_name_tool -change "$LAME" @rpath/libmp3lame.0.dylib "$APP/Contents/MacOS/Recorder"

codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Frameworks/libmp3lame.0.dylib"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"

# DMG
DMG="$DIST/100Recorder.dmg"
STAGE="$DIST/dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "100Recorder" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "✅ $APP"
echo "✅ $DMG"
