#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS_DIR="$ROOT/macos"
VERSION="0.7.0"
EXECUTABLE_NAME="SubtitleFactoryMac"
UI_MARKER="subtitle-factory-ui:professional-v2"
UI_LAYOUT_MARKER="subtitle-factory-ui:library-workspace-v2"
OLD_UI_MARKER="ai-settings-dialog"

export SUBTITLE_FACTORY_DISTRIBUTION_CHANNEL="direct"
STAGE_DIR="$(mktemp -d /tmp/subtitle-factory-native-stage.XXXXXX)"

cleanup_build_outputs() {
  if [ -d "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR"
  fi
  for generated_dir in \
    "$ROOT/frontend/dist" \
    "$ROOT/frontend/src-tauri/target" \
    "$ROOT/frontend/src-tauri/backend-runtime" \
    "$ROOT/backend/build" \
    "$ROOT/backend/dist" \
    "$ROOT/.pytest_cache" \
    "$ROOT/backend/.pytest_cache"; do
    if [ -d "$generated_dir" ]; then
      find "$generated_dir" -depth -delete
    fi
  done
  while IFS= read -r -d '' cache_dir; do
    find "$cache_dir" -depth -delete
  done < <(find "$ROOT/backend" "$ROOT/frontend" "$ROOT/scripts" \
    \( -path "$ROOT/backend/.venv" -o -path "$ROOT/frontend/node_modules" \) -prune -o \
    -type d -name __pycache__ -print0)
}

trap cleanup_build_outputs EXIT

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "v${VERSION} 原生 Release 只能在 Apple Silicon macOS 上构建。" >&2
  exit 1
fi

SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
if [ -d "$SDK_265" ]; then
  export SDKROOT="$SDK_265"
fi

echo "==> 1/6 检查版本同步与发布标记..."
"$ROOT/backend/.venv/bin/python" "$ROOT/scripts/check-versions.py"
if ! rg -F "$UI_MARKER" "$MACOS_DIR/Sources" >/dev/null \
  || ! rg -F "$UI_LAYOUT_MARKER" "$MACOS_DIR/Sources" >/dev/null; then
  echo "原生客户端源码缺少发布 UI 标记 ($UI_MARKER / $UI_LAYOUT_MARKER)。" >&2
  exit 1
fi
if rg -n "AISettingsDialog" "$MACOS_DIR/Sources" >/dev/null; then
  echo "原生客户端源码错误引用了旧 AISettingsDialog。" >&2
  exit 1
fi

echo "==> 2/6 构建并自检内嵌 Python Sidecar 运行时..."
"$ROOT/scripts/verify-release-runtime.sh"
"$ROOT/scripts/build-sidecar.sh"

echo "==> 3/6 编译 Release 优化版原生 SwiftUI 客户端..."
swift build -c release --package-path "$MACOS_DIR"
BIN_DIR="$(swift build -c release --package-path "$MACOS_DIR" --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE_NAME"
if [ ! -x "$BIN_PATH" ]; then
  echo "未找到 Release 可执行文件：$BIN_PATH" >&2
  exit 1
fi

echo "==> 4/6 组装并签名 字幕工厂.app..."
STAGE_APP="$STAGE_DIR/字幕工厂.app"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources/backend-runtime"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
chmod +x "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"

if [ -f "$ROOT/frontend/src-tauri/icons/icon.icns" ]; then
  cp "$ROOT/frontend/src-tauri/icons/icon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
  cp "$ROOT/frontend/src-tauri/icons/icon.icns" "$STAGE_APP/Contents/Resources/icon.icns"
fi
if [ -f "$ROOT/frontend/src/assets/branding/app-icon-ui.png" ]; then
  cp "$ROOT/frontend/src/assets/branding/app-icon-ui.png" "$STAGE_APP/Contents/Resources/app-icon-ui.png"
fi
if [ -f "$ROOT/frontend/src-tauri/PrivacyInfo.xcprivacy" ]; then
  cp "$ROOT/frontend/src-tauri/PrivacyInfo.xcprivacy" "$STAGE_APP/Contents/Resources/PrivacyInfo.xcprivacy"
fi

ditto "$ROOT/frontend/src-tauri/backend-runtime" "$STAGE_APP/Contents/Resources/backend-runtime"

cat > "$STAGE_APP/Contents/Info.plist" <<EOF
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
  <string>com.subtitlefactory.desktop</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>字幕工厂</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.video</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Subtitle Factory. All rights reserved.</string>
  <key>UIDesignRequiresCompatibility</key>
  <false/>
</dict>
</plist>
EOF

PACKAGED_RUNTIME_ROOT="$STAGE_APP/Contents/Resources/backend-runtime"
"$ROOT/scripts/restore-packaged-runtime-symlinks.sh" \
  "$ROOT/frontend/src-tauri/backend-runtime" "$PACKAGED_RUNTIME_ROOT"
xattr -cr "$STAGE_APP"
codesign --force --options runtime --sign - "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
codesign --force --options runtime --sign - "$STAGE_APP"
"$ROOT/scripts/restore-packaged-runtime-symlinks.sh" \
  "$ROOT/frontend/src-tauri/backend-runtime" "$PACKAGED_RUNTIME_ROOT"

echo "==> 5/6 校验架构、签名与运行时完整性..."
codesign --verify --deep --strict "$STAGE_APP"
"$ROOT/scripts/verify-macos-deployment-target.sh" "$STAGE_APP" "26.0"
PACKAGED_BIN="$PACKAGED_RUNTIME_ROOT/bin"
"$ROOT/scripts/verify-release-runtime.sh" "$PACKAGED_BIN"

APP_EXE="$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
if [ "$(lipo -archs "$APP_EXE" 2>/dev/null || true)" != "arm64" ]; then
  echo "最终 App 可执行文件不是纯 arm64：$APP_EXE" >&2
  exit 1
fi
if ! strings "$APP_EXE" | rg -F "$UI_MARKER" >/dev/null; then
  echo "最终 App 可执行文件缺少 professional-v2 标记。" >&2
  exit 1
fi
if ! strings "$APP_EXE" | rg -F "$UI_LAYOUT_MARKER" >/dev/null; then
  echo "最终 App 可执行文件缺少 library-workspace-v2 标记。" >&2
  exit 1
fi
if strings "$APP_EXE" | rg -F "$OLD_UI_MARKER" >/dev/null; then
  echo "最终 App 可执行文件包含旧 UI 标记：$OLD_UI_MARKER" >&2
  exit 1
fi

echo "==> 6/6 归档旧版 App 并部署新版至根目录..."
pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true
pkill -x "subtitle-backend" 2>/dev/null || true

FINAL_APP="$ROOT/字幕工厂.app"
if [ -d "$FINAL_APP" ]; then
  ARCHIVE_DIR="$ROOT/release-archive/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$ARCHIVE_DIR"
  mv "$FINAL_APP" "$ARCHIVE_DIR/"
  echo "已归档旧版 App 至：$ARCHIVE_DIR/字幕工厂.app"
fi

ditto "$STAGE_APP" "$FINAL_APP"
codesign --verify --deep --strict "$FINAL_APP"

if ! strings "$FINAL_APP/Contents/MacOS/$EXECUTABLE_NAME" | rg -F "$UI_MARKER" >/dev/null \
  || ! strings "$FINAL_APP/Contents/MacOS/$EXECUTABLE_NAME" | rg -F "$UI_LAYOUT_MARKER" >/dev/null; then
  echo "根目录最终 App 缺少必需的 UI 发布标记。" >&2
  exit 1
fi

echo "原生 Release App 打包成功：$FINAL_APP"
