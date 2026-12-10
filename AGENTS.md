---
description: ACC 用量监测项目的自动加载工程总纲：接管全部 Git 版本管理、迭代发布与三阶段 /swarm 审计口令映射。
---

# AGENTS.md — ACC 用量监测（ACCUsageMonitor）协作总纲

本文件会被 Antigravity 及主流 AI 编程助手在每次新对话中自动加载。

## 1. 协作定位（必须遵守）
- **用户是非技术产品负责人，只通过自然语言在对话中沟通**。
- **全部技术与版本管理流程由 AI 全权接管**：需求池登记（`docs/BACKLOG.md`）、分支创建、代码开发、单元测试、Release 打包签名、`--probe` 实测、重启桌面小组件、`CHANGELOG.md` 维护、版本号升级、Git 提交/打 Tag、紧急回滚均由 AI 自动完成，**不要让用户去终端敲命令**（除非涉及必须由用户本人操作的登录授权或肉眼界面确认）。
- 回复保持简洁直白：用通俗中文汇报“改了什么、界面怎么变、验收结果如何”，附带 2–3 条用户只需肉眼点一点即可确认的检查点。

## 2. 三句口令自动执行审计闭环（兼容 Antigravity / Claude Code / Codex，严禁让用户复制长 Prompt）

当用户在对话中说出以下三类短指令之一时，**必须先完整读取对应章节的 [`docs/SWARM_AUDIT_PROMPT.md`](docs/SWARM_AUDIT_PROMPT.md)** 与 [`CHANGELOG.md`](CHANGELOG.md) 中的 `Known-Deferred` 清单，再严格按模板执行：

| 用户口令（含同义表达） | AI 自动执行动作 |
|---|---|
| **`/swarm 全量审计`**（Antigravity）<br>**`全量审计`**（Claude Code / Codex） | 读取 `docs/SWARM_AUDIT_PROMPT.md` **第一节** + `CHANGELOG.md` 的 Known-Deferred 清单 → 启动 4 名并行只读审计员（架构/质量/安全/体验）+ 1 名独立 Verifier 实测核验 → 输出去重后的 P0/P1/P2 清单与 100% ID 核查表。**严格只读，不改任何文件。** |
| **`开始收敛修复`**（三端通用，或“按清单修复”） | 读取 `docs/SWARM_AUDIT_PROMPT.md` **第二节**七条防回归护栏 → 在当前工作分支小步修复全部 P0/P1（及零风险高收益 P2）→ 横向清扫同类模式 → 补回归测试 → 完成单测、打包签名、`--probe`、重启 GUI 与崩溃日志检查 → 登记 Known-Deferred 清单。 |
| **`/swarm 增量复审`**（Antigravity）<br>**`增量复审`**（Claude Code / Codex） | 读取 `docs/SWARM_AUDIT_PROMPT.md` **第三节** + `git diff main...HEAD` + Known-Deferred 清单 → 启动 2 名只读复审员（并发安全 + 交互状态机）+ 1 名独立 Verifier → 给出明确 **PASS** 或 **BLOCK** 封板裁决。**严格只读，不改任何文件。** |

> **跨工具执行差异**：
> - **Antigravity**：需带 `/swarm` 前缀触发原生 Swarm 面板；若用户未带 `/swarm` 仅说“全量审计/增量复审”，简短提醒用户发送 `/swarm 全量审计` 或 `/swarm 增量复审`（不要私自擅自启动 swarm）。
> - **Claude Code / Codex**：无 `/swarm` 命令，用户直接说 `全量审计` / `增量复审` 即可，AI 使用各自原生并行只读 Subagent 执行（若当前环境未启用子代理，则按角色分步独立完成并做独立核验）。

## 3. 版本管理与迭代全流程由 AI 自动接管

涉及任何功能开发、缺陷修复、发版或回滚前，**必须按 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md) 执行**：
- **需求池管理（[`docs/BACKLOG.md`](docs/BACKLOG.md)）**：用户提出待办需求或询问进度时，自动在 `docs/BACKLOG.md` 分配 `BL-XXX` 编号登记/更新并提交；开工做某条需求时标为 `进行中`，发版归档时标为 `已完成` 并填入版本号 `vX.Y.Z`。
- **新需求 / 大改动启动时**：先检查 `git status`，在 `main` 基础上自动切出 `feat/<slug>` / `fix/<slug>` / `perf/<slug>` 分支再改代码（禁止在 `main` 上做未验收的大改动）。
- **改动完成后**：自动执行端到端验收（`TMPDIR=/tmp ./scripts/build_app.sh` + `--probe` + 重启 `dist/ACC用量监测.app` + 检查崩溃日志），按 Conventional Commits 提交并更新 `CHANGELOG.md` 的 `[Unreleased]`。
- **用户说“发布新版本” / “封板发版”时**：按 `docs/AGENT_PLAYBOOK.md` 自动完成分支合并回 `main`、`CHANGELOG.md` 归档、运行 `./scripts/release.sh <patch|minor|major>` 升版本号+全量单测+签名+打 Tag `vX.Y.Z`，并重启最新版桌面小组件。
- **用户说“回滚到上一版” / “回退到 vX.Y.Z”时**：按 `docs/AGENT_PLAYBOOK.md` 安全保留未提交改动，切至目标 Tag 重建并重启旧版应用，向用户确认恢复。

## 4. 本项目不可违反的技术红线
1. **工具链限制**：macOS 27.2.1 arm64 / Swift 6.4.2 / **仅安装 CommandLineTools**（无 Xcode、无 `XCTest`、无 `SwiftUIMacros`）→ **`WidgetView.swift` 严禁使用 `@State`**（视图状态放 `@Observable WidgetUIState`）；单元测试仅用 Swift Testing，**不要跑裸 `swift test`，统一用 `TMPDIR=/tmp ./scripts/build_app.sh`**（已内置插件路径与签名校验）。
2. **系统目标**：部署目标 **macOS 14.0** → 严禁使用 macOS 15+ 专属 API（如 `Synchronization.Mutex`），统一用 `OSAllocatedUnfairLock`。
3. **签名与权限**：本地为 Ad-hoc Hardened Runtime 签名；严禁使用已废弃的 `kSecUseAuthenticationUIFail` 或全局 `SecKeychainSetUserInteractionAllowed`。
4. **安全底线**：严禁弱化 `CLIEnvironment`（路径/环境变量隔离，同时保留对 `/opt/homebrew/bin` `0775 admin(80)` 的兼容）、`Sanitizer`（全规则簇脱敏）、`UsageStore`（OSLog `privacy: .private`）、`UsageCacheStore`（目录 fd `0700`/`0600`）与 `SingleInstanceGuard`（`O_EXLOCK | O_CLOEXEC`）。
5. **产品与 UI 既有约定**（`BL-019` 起）：保持 C1 Liquid Glass 卡片，分「标准 / 极简」两种样式、外观直接跟随系统；**五档颜色只看剩余百分比、不做用完时间预测**（≥50% 不上色、<50% 数字与进度线变黄、<30% 整格黄、<10% 整格红、0% 红色沙漏 + 多久恢复；同服务主「每周」额度 <10% 时 5 小时格变淡；刷新失败的旧数据灰色虚线框）；**文字精简到极限**（无「剩余额度」标题、无底栏、无套餐徽章与 `Full`——徽章放悬停说明；服务名 `Codex`/`Claude`/`Agy`；更新时间与刷新/更多按钮仅悬停时出现在「每周」右侧；全部文字单行、不换行、不溢出，核心百分比 `layoutPriority(2)`）；三家自绘高识别度图标（Codex 绳结、Claude 光芒、Gemini 渐变四角星）；无 `info.circle` 与模型展开列表；Antigravity 单行 `Gemini` 样式对齐 Codex/Claude；双端统一菜单项（立即刷新、隐藏/显示桌面小组件、隐藏/显示菜单栏额度、监控服务、卡片样式、窗口层级、自动刷新频率、退出；「全部开启」支持全选打钩与点击反选全关）；菜单栏为「图标 + 5小时/每周」横条（按五档上色）及停用服务零后台请求语义（详见 `docs/AGENT_PLAYBOOK.md`）。
6. **应用名与图标**（`BL-021` 起）：应用名「ACC 用量监测」（英文 ACC Usage Monitor；ACC = Antigravity · Claude Code · Codex），应用包 `ACC用量监测.app`、程序 `ACCUsageMonitor`、应用 ID `com.koolee.accusagemonitor`、偏好键前缀 `accUsageMonitor.`（旧 ID `com.koolee.usagemonitor` 只用于一次性设置搬家与开机自启残留清理）。应用图标为深夜蓝底三道同心弧（陶土橙 / 珍珠白 / 蓝紫渐变）+ 中心星光，只用配色呼应三家、不放商标；菜单栏隐藏额度或未选服务时显示同款单色标志 `AppMark`。
