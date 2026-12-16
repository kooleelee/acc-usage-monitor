#!/usr/bin/env bash
# 重新生成说明书截图 docs/images/widget-snapshot-{light,dark}.png（BL-028）与 GitHub 社交预览图 social-preview.png（BL-029）。
# 改动卡片、极简卡片或菜单栏横条的外观后运行一次，再肉眼核对两张图。
# 用的是应用自己的视图代码（Sources/ACCUsageMonitor，除 main.swift / ProbeCommand.swift），演示数据见 render_screenshots.swift。
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/accusagemonitor-render.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK"
SRC="$ROOT_DIR/Sources"
IMG="$ROOT_DIR/docs/images"

swiftc -O -swift-version 6 -parse-as-library -emit-library -emit-module -module-name ACCUsageMonitorCore \
    "$SRC"/ACCUsageMonitorCore/*.swift -o "$WORK/libACCUsageMonitorCore.dylib" \
    -Xlinker -install_name -Xlinker "$WORK/libACCUsageMonitorCore.dylib" \
    -emit-module-path "$WORK/ACCUsageMonitorCore.swiftmodule"

VIEW_SOURCES=()
for f in "$SRC"/ACCUsageMonitor/*.swift; do
    case "$(basename "$f")" in main.swift|ProbeCommand.swift) ;; *) VIEW_SOURCES+=("$f") ;; esac
done
cp "$ROOT_DIR/scripts/render_screenshots.swift" "$WORK/main.swift"
swiftc -O -swift-version 6 -I "$WORK" -L "$WORK" -lACCUsageMonitorCore "${VIEW_SOURCES[@]}" "$WORK/main.swift" -o "$WORK/render"

cp "$IMG/widget-snapshot-light.png" "$WORK/bg-light.png"
cp "$IMG/widget-snapshot-dark.png" "$WORK/bg-dark.png"
"$WORK/render" "$IMG/widget-snapshot-light.png" "$IMG/widget-snapshot-dark.png" "$WORK/bg-light.png" "$WORK/bg-dark.png"
echo "已生成：$IMG/widget-snapshot-light.png 与 widget-snapshot-dark.png（README 中 width 与画布宽度一致时无需改动）"

# GitHub 社交预览图由浅色截图合成（BL-029）；图片有变化时要在 GitHub 网页上重新上传。
swiftc -O -swift-version 6 "$ROOT_DIR/scripts/render_social_preview.swift" -o "$WORK/social"
"$WORK/social" "$IMG"
echo "已生成：$IMG/social-preview.png（如与上次不同，需在 GitHub 仓库 Settings → General → Social preview 重新上传）"
