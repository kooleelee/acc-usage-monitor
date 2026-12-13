#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_FILE="$ROOT_DIR/VERSION"
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"
CHANGELOG_FILE="$ROOT_DIR/CHANGELOG.md"

usage() {
    cat <<'EOF'
用法：
  ./scripts/release.sh <patch|minor|major|X.Y.Z> [--dry-run]

说明：
  1. 校验 Git 工作区干净且位于 main 分支（--dry-run 仅预览不改动）
  2. 校验 CHANGELOG.md 已包含目标版本条目（## [X.Y.Z]）
  3. 同步更新 VERSION 与 Resources/Info.plist 版本号
  4. 执行 scripts/build_app.sh（全量单测 + Release 构建 + 代码签名校验）
  5. 提交版本变更并创建带注释的 Git Tag（vX.Y.Z），不会自动 push
EOF
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
    usage
    exit 1
fi

TARGET_ARG="$1"
DRY_RUN=0
if [[ $# -eq 2 ]]; then
    if [[ "$2" == "--dry-run" ]]; then
        DRY_RUN=1
    else
        echo "错误：不支持的选项 '$2'（仅支持 --dry-run）" >&2
        usage
        exit 1
    fi
fi

if [[ ! -f "$VERSION_FILE" ]]; then
    echo "错误：缺少 $VERSION_FILE" >&2
    exit 1
fi

CURRENT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
if [[ ! "$CURRENT_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "错误：当前 VERSION 格式无效：$CURRENT_VERSION" >&2
    exit 1
fi
CUR_MAJOR="${BASH_REMATCH[1]}"
CUR_MINOR="${BASH_REMATCH[2]}"
CUR_PATCH="${BASH_REMATCH[3]}"

case "$TARGET_ARG" in
    patch)
        NEW_VERSION="${CUR_MAJOR}.${CUR_MINOR}.$((CUR_PATCH + 1))"
        ;;
    minor)
        NEW_VERSION="${CUR_MAJOR}.$((CUR_MINOR + 1)).0"
        ;;
    major)
        NEW_VERSION="$((CUR_MAJOR + 1)).0.0"
        ;;
    *)
        if [[ "$TARGET_ARG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            NEW_VERSION="$TARGET_ARG"
        else
            echo "错误：不支持的版本参数 '$TARGET_ARG'（应为 patch|minor|major|X.Y.Z）" >&2
            exit 1
        fi
        ;;
esac

TAG_NAME="v${NEW_VERSION}"
echo "==> 发布计划：$CURRENT_VERSION -> $NEW_VERSION (Tag: $TAG_NAME)"

if ! git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "错误：当前目录尚未初始化 Git 仓库" >&2
    exit 1
fi

CURRENT_BRANCH="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"
if [[ "$CURRENT_BRANCH" != "main" ]]; then
    echo "错误：当前分支为 '$CURRENT_BRANCH'，请先合并并切换到 main 分支再发布" >&2
    exit 1
fi

if [[ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
    echo "错误：Git 工作区存在未提交改动，请先提交或暂存后再发布" >&2
    exit 1
fi

if git -C "$ROOT_DIR" rev-parse -q --verify "refs/tags/$TAG_NAME" >/dev/null; then
    echo "错误：Tag $TAG_NAME 已存在" >&2
    exit 1
fi

ESCAPED_VERSION="${NEW_VERSION//./\\.}"
if [[ ! -f "$CHANGELOG_FILE" ]] || ! grep -q "^## \[${ESCAPED_VERSION}\]" "$CHANGELOG_FILE"; then
    echo "错误：CHANGELOG.md 中未找到 '## [$NEW_VERSION]' 章节，请先整理更新日志再发布" >&2
    exit 1
fi

NEXT_BUILD="$(( $(git -C "$ROOT_DIR" rev-list --count HEAD) + 1 ))"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] 将更新 VERSION=${NEW_VERSION}，CFBundleVersion=${NEXT_BUILD}"
    echo "[dry-run] 将执行 ./scripts/build_app.sh 并创建提交与 Tag $TAG_NAME"
    echo "[dry-run] 将生成分发压缩包 dist/ACCUsageMonitor-${TAG_NAME}-macOS-arm64.zip"
    exit 0
fi

# 构建或打包失败时把版本号改回去：工作区在上面已确认是干净的，这样修好后可以直接重跑本脚本。
RELEASE_COMMITTED=0
restore_version_files() {
    if [[ "$RELEASE_COMMITTED" -eq 0 ]]; then
        # 从 HEAD 取回（同时清掉暂存区），提交前一步失败时文件可能已被 git add。
        if git -C "$ROOT_DIR" checkout HEAD -- VERSION Resources/Info.plist 2>/dev/null; then
            echo "发布未完成：已把 VERSION 与 Resources/Info.plist 恢复为发布前的状态" >&2
        else
            echo "发布未完成，且未能自动恢复：请运行 git checkout HEAD -- VERSION Resources/Info.plist" >&2
        fi
    fi
}
trap restore_version_files EXIT

printf '%s\n' "$NEW_VERSION" > "$VERSION_FILE"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $NEW_VERSION" "$INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEXT_BUILD" "$INFO_PLIST"

echo "==> 执行全量单测、Release 构建与签名验证..."
TMPDIR=/tmp UM_BUILD_NUMBER="$NEXT_BUILD" UM_BUILD_LABEL="$TAG_NAME" "$ROOT_DIR/scripts/build_app.sh"

# BL-007: zip for sharing (ASCII name survives GitHub Releases and chat apps; ditto keeps the signature intact).
# Built before the commit and tag, so a packaging failure never leaves a half-finished release behind.
ZIP_PATH="$ROOT_DIR/dist/ACCUsageMonitor-${TAG_NAME}-macOS-arm64.zip"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$ROOT_DIR/dist/ACC用量监测.app" "$ZIP_PATH"
ZIP_SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"

echo "==> 提交发布版本号并打 Tag $TAG_NAME..."
git -C "$ROOT_DIR" add VERSION Resources/Info.plist
git -C "$ROOT_DIR" commit -m "chore(release): v${NEW_VERSION}"
RELEASE_COMMITTED=1
git -C "$ROOT_DIR" tag -a "$TAG_NAME" -m "Release ${TAG_NAME}"

echo "==> 发布完成：$TAG_NAME (Build $NEXT_BUILD)"
echo "    产物路径：$ROOT_DIR/dist/ACC用量监测.app"
echo "    分发压缩包：$ZIP_PATH"
echo "    SHA-256：$ZIP_SHA256"
echo "    同步到 GitHub：不要推送本地历史（旧提交含已删除的凭证读取代码，BL-009），按 docs/AGENT_PLAYBOOK.md 第四节第 6 步上传当前代码快照"
