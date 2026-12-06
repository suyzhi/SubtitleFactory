#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS_DIR="$ROOT/macos"
APP_BUNDLE="$MACOS_DIR/.build/字幕工厂原生版.app"
EXECUTABLE_NAME="SubtitleFactoryMac"

SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
if [ -d "$SDK_265" ]; then
  export SDKROOT="$SDK_265"
fi

echo "正在以 Release 优化模式编译原生 macOS 客户端 (SwiftUI + Liquid Glass)..."
swift build -c release --package-path "$MACOS_DIR"

BIN_DIR="$(swift build -c release --package-path "$MACOS_DIR" --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE_NAME"

if [ ! -x "$BIN_PATH" ]; then
  echo "未找到编译产物：$BIN_PATH" >&2
  exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"

if [ -f "$ROOT/frontend/src-tauri/icons/icon.icns" ]; then
  cp "$ROOT/frontend/src-tauri/icons/icon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
if [ -f "$ROOT/frontend/src/assets/branding/app-icon-ui.png" ]; then
  cp "$ROOT/frontend/src/assets/branding/app-icon-ui.png" "$APP_BUNDLE/Contents/Resources/app-icon-ui.png"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>字幕工厂</string>
  <key>CFBundleExecutable</key>
  <string>SubtitleFactoryMac</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.subtitlefactory.macos.native</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>字幕工厂</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.7.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>UIDesignRequiresCompatibility</key>
  <false/>
  <key>LSEnvironment</key>
  <dict>
    <key>SUBTITLE_FACTORY_REPO_ROOT</key>
    <string>$ROOT</string>
  </dict>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_BUNDLE"

if [ "${1:-}" = "--build-only" ]; then
  echo "仅构建完成：$APP_BUNDLE"
  exit 0
fi

pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true
open "$APP_BUNDLE"
echo "已启动：$APP_BUNDLE"
