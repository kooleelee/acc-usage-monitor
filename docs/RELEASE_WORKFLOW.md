# 版本管理与功能迭代流程

本项目采用 **单主干（`main`）+ 短生命周期功能分支 + 语义化版本（SemVer）+ 带注释 Tag** 的轻量版本管理流程，兼顾本地单人高效开发与随时回滚能力。

---

## 一、版本号规范（SemVer）

单一版本源为仓库根目录的 [`VERSION`](../VERSION)（与 `Resources/Info.plist` 同步）：

- **`MAJOR.MINOR.PATCH`**（例如 `1.1.0`）
  - **`PATCH`（`1.1.1`）**：纯 Bug 修复、脱敏/安全补修、文案与小幅样式修正（不改对外行为与偏好键兼容）。
  - **`MINOR`（`1.2.0`）**：新增数据源/交互功能、视图改版、性能优化（保持缓存与配置向后兼容）。
  - **`MAJOR`（`2.0.0`）**：破坏性配置/缓存结构变更或重大架构重写。
- **Build 号（`CFBundleVersion`）**：`scripts/build_app.sh` 打包时自动读取 `git rev-list --count HEAD` 写入产物 `Info.plist`，同时记录 `UMGitCommit`（短 SHA，未提交改动时附 `-dirty`），**不会污染源码目录的 `Resources/Info.plist`**。

---

## 二、分支与提交约定

### 分支命名
- `main`：始终保持「可编译、全单测通过、已通过审计封板」的可发布状态。
- 功能开发：`feat/<简短名称>`（如 `feat/cursor-provider`）
- 缺陷修复：`fix/<简短名称>`（如 `fix/countdown-truncation`）
- 性能优化：`perf/<简短名称>`（如 `perf/idle-wakeups`）
- 只改文档：`docs/<简短名称>`（如 `docs/review-fixes`）

### 提交信息（Conventional Commits）
```text
feat: 新增 Cursor 额度监测数据源
fix: 修复附加周额度格倒计时截断
perf: 优化后台倒计时定时器唤醒频率
security: 补齐 x-api-key 嵌套转义脱敏规则
test: 补充 ClaudeCodeProvider /usage 解析单测
docs: 更新审计规范
chore(release): v1.2.0
```

---

## 三、标准迭代 5 步闭环

### 第 1 步：从 `main` 切出工作分支
```bash
git checkout main
git checkout -b feat/<feature-name>
```

### 第 2 步：小步实现并随时验证
- 编码完成后运行一键验收脚本：
```bash
TMPDIR=/tmp ./scripts/acceptance.sh   # 单测 + 编译签名 + --probe + 重启小组件 + 崩溃日志检查
```
- 在 [`CHANGELOG.md`](../CHANGELOG.md) 的 `## [Unreleased]` 下实时记录本次改动（新增 / 变更 / 修复）。

### 第 3 步：执行 `/swarm` 审计与收敛封板
按 [`docs/SWARM_AUDIT_PROMPT.md`](SWARM_AUDIT_PROMPT.md)（V3）节奏推进：
1. **大功能/里程碑**：跑 **阶段一（全量基线只读审计）**；小改动可直接基于 `git diff main...HEAD` 复核。
2. **修复阶段**：按 **阶段二（小步收敛修复）** 关闭全部 P0/P1，并更新 Known-Deferred 清单。
3. **封板前**：基于 `git diff main...HEAD` 跑 **阶段三（增量回归复审）**，获得 **PASS** 裁决后不再发散。

### 第 4 步：合并回 `main` 并整理更新日志
1. 将工作分支合并回 `main`：
   ```bash
   git checkout main
   git merge --no-ff feat/<feature-name>
   ```
2. 在 `CHANGELOG.md` 中将 `## [Unreleased]` 下的本轮条目归档为目标版本号（例如 `## [1.2.0] - YYYY-MM-DD`，`Known-Deferred` 留在 `[Unreleased]` 下）；同时在 [`docs/BACKLOG.md`](BACKLOG.md) 把已完成的需求填上版本号与日期、移入归档表，然后提交：
   ```bash
   git add CHANGELOG.md docs/BACKLOG.md README.md
   git commit -m "docs: 整理 v1.2.0 更新日志"
   ```

### 第 5 步：一键发布并打版本 Tag
```bash
# 先预览（不改文件、不提交）
./scripts/release.sh minor --dry-run

# 正式发布（自动更新 VERSION & Info.plist -> 全量单测/构建/签名 -> 提交 -> 打 vX.Y.Z Tag）
./scripts/release.sh minor
```
脚本不会推送。**不要把本地仓库推送到 GitHub**：`v1.1.0`、`v1.2.0` 的历史提交含已删除的读取 Claude 凭证代码（`BL-009`），公开仓库只接收当前代码快照，做法见 [`AGENT_PLAYBOOK.md`](AGENT_PLAYBOOK.md) 第四节第 6 步（仅在用户明确要求时执行）。

---

## 四、快速回滚与版本对比

- **查看历史版本**：`git tag -l -n1`
- **对比任意两版源码改动**：`git diff v1.1.0..HEAD --stat`
- **紧急回滚并重建旧版 `.app`**（以 `v1.5.3` 为例；不要回到 `v1.2.0` 及更早，那些版本还会直接读取 Claude 凭证，见 `BL-009`）：
  ```bash
  git checkout v1.5.3
  TMPDIR=/tmp ./scripts/build_app.sh
  open dist/ACC用量监测.app
  ```
  `v1.5.1` 及更早的标签构建出的是旧名 `dist/AI用量监测.app`（旧应用 ID），与新版各有一把单实例锁、各存一份设置：先从菜单栏「退出」当前的 ACC 用量监测，再打开旧应用；回到新版前同样先退出旧应用，否则两个小组件会同时运行。
- 回滚验证完成后切回主干：`git checkout main`
