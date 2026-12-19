#!/usr/bin/env bash
# 一键验收：改完代码后运行一次，全部通过即满足「完成标准」中的验收部分（BL-022）。
#   1. build_app.sh：全部单元测试 + Release 编译 + 签名校验
#   2. --probe：各已启用服务能读到真实额度（需要网络）
#   3. 重启桌面小组件，确认进程存活
#   4. 检查本次运行期间是否出现新的崩溃日志
# 任一步失败即停止，并在最后一行说明哪一步、为什么失败。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/ACC用量监测.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/ACCUsageMonitor"
CRASH_DIR="$HOME/Library/Logs/DiagnosticReports"

MARKER="$(mktemp "${TMPDIR:-/tmp}/accusagemonitor-accept.XXXXXX")"
trap 'rm -f "$MARKER"' EXIT

fail() {
    echo
    echo "验收失败：$1" >&2
    exit 1
}

echo "==> [1/4] 单元测试 + Release 编译 + 签名校验"
"$ROOT_DIR/scripts/build_app.sh" || fail "build_app.sh 未通过（单测、编译或签名，见上方输出）"

echo "==> [2/4] --probe 读取各已启用服务"
"$APP_BIN" --probe --require-provider
PROBE_STATUS=$?
if [[ $PROBE_STATUS -eq 2 ]]; then
    fail "真实额度读取未验证（当前未启用任何监控服务，请先在菜单「监控服务」中至少勾选一项后再验收）"
elif [[ $PROBE_STATUS -ne 0 ]]; then
    fail "--probe 退出码非 0（多为网络、未登录或命令行未安装，见上方输出）"
fi

echo "==> [3/4] 重启桌面小组件"
pkill -x ACCUsageMonitor 2>/dev/null || true
# 等旧进程真正退出（最多约 5 秒）：它还在时新启动的一份拿不到单实例锁，会立刻自行退出，被误判为启动失败。
for _ in {1..25}; do
    pgrep -x ACCUsageMonitor >/dev/null || break
    sleep 0.2
done
pgrep -x ACCUsageMonitor >/dev/null && fail "旧的小组件进程 5 秒内没有退出"
open "$APP_BUNDLE" || fail "无法打开 $APP_BUNDLE"
sleep 3
pgrep -x ACCUsageMonitor >/dev/null || fail "小组件启动后 3 秒内退出"

echo "==> [4/4] 检查新崩溃日志"
if [[ -d "$CRASH_DIR" ]]; then
    NEW_CRASHES="$(find "$CRASH_DIR" -maxdepth 1 -newer "$MARKER" -iname '*ACCUsageMonitor*' 2>/dev/null)"
    [[ -z "$NEW_CRASHES" ]] || fail "出现新的崩溃日志：$NEW_CRASHES"
fi

echo
echo "验收通过：单测、编译签名、--probe、小组件重启、崩溃日志检查全部正常。"
