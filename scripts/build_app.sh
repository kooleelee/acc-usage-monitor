#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="ACC用量监测.app"
APP_BUNDLE="$DIST_DIR/$APP_NAME"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

SKIP_TESTS=0
if [[ "${1:-}" == "--skip-tests" ]]; then
    SKIP_TESTS=1
fi

# Private 0700 temp directory for module cache & SPM scratch (F-08), cleaned automatically on exit.
WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/accusagemonitor-build.XXXXXX")"
chmod 700 "$WORK_TMP"
trap 'rm -rf "$WORK_TMP"' EXIT

MODULE_CACHE="$WORK_TMP/module-cache"
SCRATCH_DIR="$WORK_TMP/spm-scratch"
mkdir -p "$MODULE_CACHE" "$SCRATCH_DIR"

export TMPDIR="$WORK_TMP"
export CLANG_MODULE_CACHE_PATH="$MODULE_CACHE"
export SWIFT_MODULECACHE_PATH="$MODULE_CACHE"

DEV_DIR="$(xcode-select -p 2>/dev/null || echo /Library/Developer/CommandLineTools)"
TESTING_PLUGIN_DIR="$DEV_DIR/usr/lib/swift/host/plugins/testing"
EXTRA_TEST_FLAGS=()
if [[ -d "$TESTING_PLUGIN_DIR" ]]; then
    EXTRA_TEST_FLAGS+=(-Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGIN_DIR")
fi

if [[ "$SKIP_TESTS" -eq 0 ]]; then
    echo "==> 运行 Swift Testing 单元测试..."
    swift test \
        --disable-sandbox \
        --package-path "$ROOT_DIR" \
        --scratch-path "$SCRATCH_DIR" \
        --enable-swift-testing \
        --disable-xctest \
        ${EXTRA_TEST_FLAGS[@]+"${EXTRA_TEST_FLAGS[@]}"}
fi

echo "==> 通过 SwiftPM 编译 Release 二进制..."
BUILD_ARGS=(
    --disable-sandbox
    --package-path "$ROOT_DIR"
    --scratch-path "$SCRATCH_DIR"
    -c release
    --product ACCUsageMonitor
)
if [[ -n "${BUILD_ARCH:-}" ]]; then
    BUILD_ARGS+=(--arch "$BUILD_ARCH")
fi

swift build "${BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/ACCUsageMonitor"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "错误：未找到编译产物 $BIN_PATH" >&2
    exit 1
fi

echo "==> 组装应用包 $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/ACCUsageMonitor"
strip -x "$MACOS_DIR/ACCUsageMonitor" 2>/dev/null || true
chmod 755 "$MACOS_DIR/ACCUsageMonitor"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

# Stamp version metadata from VERSION + Git (without dirtying Resources/Info.plist).
APP_VERSION=""
if [[ -f "$ROOT_DIR/VERSION" ]]; then
    APP_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
fi
if [[ -n "$APP_VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$CONTENTS_DIR/Info.plist"
fi
# SEC-2: release.sh passes the final build number and tag, because it builds before creating the release commit
# (otherwise the zip would carry the previous commit, "-dirty" and a build number one short of the tag).
if [[ -n "${UM_BUILD_NUMBER:-}" || -n "${UM_BUILD_LABEL:-}" ]]; then
    if [[ ! "${UM_BUILD_NUMBER:-}" =~ ^[0-9]+$ || ! "${UM_BUILD_LABEL:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "错误：UM_BUILD_NUMBER 必须是数字、UM_BUILD_LABEL 必须形如 v1.2.3（两者需同时提供）" >&2
        exit 1
    fi
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $UM_BUILD_NUMBER" "$CONTENTS_DIR/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :UMGitCommit" "$CONTENTS_DIR/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :UMGitCommit string $UM_BUILD_LABEL" "$CONTENTS_DIR/Info.plist"
elif git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    GIT_BUILD_NUM="$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || true)"
    GIT_SHA="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$(git -C "$ROOT_DIR" status --porcelain 2>/dev/null)" ]]; then
        GIT_SHA="${GIT_SHA}-dirty"
    fi
    if [[ -n "$GIT_BUILD_NUM" && "$GIT_BUILD_NUM" =~ ^[0-9]+$ ]]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $GIT_BUILD_NUM" "$CONTENTS_DIR/Info.plist"
    fi
    if [[ -n "$GIT_SHA" ]]; then
        /usr/libexec/PlistBuddy -c "Delete :UMGitCommit" "$CONTENTS_DIR/Info.plist" >/dev/null 2>&1 || true
        /usr/libexec/PlistBuddy -c "Add :UMGitCommit string $GIT_SHA" "$CONTENTS_DIR/Info.plist"
    fi
fi
STAMPED_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$CONTENTS_DIR/Info.plist")"
STAMPED_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$CONTENTS_DIR/Info.plist")"
echo "    版本：$STAMPED_VER (Build $STAMPED_BUILD)"

echo "==> 生成应用图标 AppIcon.icns..."
swift -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/scripts/make_icon.swift" "$RESOURCES_DIR/AppIcon.icns"

echo "==> 代码签名（按组件签名，不使用已弃用 --deep）..."
SIGN_ID="${CODESIGN_IDENTITY:--}"
if [[ "$SIGN_ID" == "-" ]]; then
    codesign --force --options runtime --sign - "$MACOS_DIR/ACCUsageMonitor"
    codesign --force --options runtime --sign - "$APP_BUNDLE"
else
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$MACOS_DIR/ACCUsageMonitor"
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP_BUNDLE"
fi

echo "==> 验证代码签名完整性..."
codesign --verify --strict --verbose=2 "$APP_BUNDLE"

echo "==> 构建完成：$APP_BUNDLE"
