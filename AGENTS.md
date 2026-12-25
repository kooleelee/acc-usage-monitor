---
description: ACC 用量监测项目的自动加载工程总纲：协作方式、三句审计口令、版本流程入口与技术红线。
---

# AGENTS.md — ACC 用量监测（ACCUsageMonitor）协作总纲

本文件会被 Antigravity、Claude Code、Codex 在每次新对话中自动加载，所以只放每次都用得上的内容；细节在 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md)，用到时再读。

## 1. 协作方式
- 用户是非技术产品负责人，只用自然语言沟通。需求池、分支、开发、测试、打包签名、`--probe`、重启小组件、更新日志、版本号、提交与 Tag、回滚都由 AI 完成，不让用户去终端敲命令——除非是只有用户本人能做的登录授权或肉眼确认界面。
- 汇报用通俗中文：改了什么、界面怎么变、验收结果如何，再附 2–3 条用户肉眼点一点就能确认的检查点。

## 2. 三句审计口令

用户不用复制长 Prompt，说口令即可。执行前读 [`docs/SWARM_AUDIT_PROMPT.md`](docs/SWARM_AUDIT_PROMPT.md) 对应章节与 [`CHANGELOG.md`](CHANGELOG.md) 的 `Known-Deferred` 清单。

| 口令 | 目标 | 产出 |
|---|---|---|
| `全量审计`（Antigravity 用 `/swarm 全量审计`） | 只读找出当前代码的真实问题，不改任何文件 | 去重并经独立核验的 P0/P1/P2 清单 |
| `开始收敛修复`（或“按清单修复”） | 在当前分支修完全部 P0/P1（及零风险高收益 P2），不引入新回归 | 修复 + 回归测试 + 验收通过 + 更新 Known-Deferred |
| `增量复审`（Antigravity 用 `/swarm 增量复审`） | 只读确认本分支修复已闭环、没有新回归 | 明确的 **PASS** 或 **BLOCK** 裁决 |

- 是否并行、分几路由 AI 按改动范围和所需上下文决定；结论交付前做一次独立核验。
- Antigravity 需要 `/swarm` 前缀才会打开原生面板；用户只说“全量审计/增量复审”时，提醒其加上前缀，不要自行启动 swarm。

## 3. 版本与迭代流程

做功能、修缺陷、发版、回滚时按 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md) 执行。要点：
- **需求池**：用户提出待办或问进度时，在 [`docs/BACKLOG.md`](docs/BACKLOG.md) 登记/更新 `BL-XXX`；开工标 `进行中`，发版标 `已完成` 并填版本号。
- **分支**：改代码前从 `main` 切出 `feat/` `fix/` `perf/` `docs/` 分支，让未验收的改动不进 `main`。
- **完成标准**：`TMPDIR=/tmp ./scripts/acceptance.sh` 通过（单测 + 编译签名 + `--probe` + 重启小组件 + 崩溃日志检查），`CHANGELOG.md` 的 `[Unreleased]` 已记一笔，按 Conventional Commits 提交。
- **发版**（用户说“发布新版本 / 封板发版”）：改第一、二位版本号前先向用户说明并等确认，补丁号由 AI 决定；不经用户要求不 `git push`。
- **回滚**（用户说“回滚到上一版 / 回退到 vX.Y.Z”）：先备份未提交改动，再切到目标 Tag 重建。

## 4. 技术红线（每条附原因）
1. **工具链**：本机只有 CommandLineTools（无 Xcode、`XCTest`、`SwiftUIMacros`）。所以 `WidgetView.swift` 不能用 `@State`（缺宏插件会编译失败，视图状态放 `@Observable WidgetUIState`）；测试只用 Swift Testing；不跑裸 `swift test`（找不到测试框架路径），用 `TMPDIR=/tmp ./scripts/build_app.sh` 或 `acceptance.sh`。
2. **最低系统 macOS 14.0**：不用 macOS 15+ 才有的 API（如 `Synchronization.Mutex`，锁用 `OSAllocatedUnfairLock`），否则老系统上无法运行。
3. **不读凭证、不碰钥匙串**（`BL-015` / `BL-009` 起）：额度只通过三家官方命令行获取。原因：读凭证会触发系统密码弹窗，也带来凭证泄露风险。
4. **安全措施不弱化**，各自防的是：`CLIEnvironment` 防止被篡改的 PATH / 环境变量让我们执行恶意程序（同时须兼容 Homebrew 的 `/opt/homebrew/bin` 为 `0775 admin(80)`：本机没装 Homebrew，但其他用户会用它装 `codex` / `agy`，去掉兼容会误杀）；`Sanitizer` 防止密钥出现在界面和日志；`UsageStore` 日志用 `privacy: .private` 防止命令行输出落进系统日志；`UsageCacheStore` 目录 `0700` / 文件 `0600` 防止其他用户读缓存；`SingleInstanceGuard`（`O_EXLOCK | O_CLOEXEC`）防止多开互相抢刷新。
5. **产品与 UI 约定**：五档颜色、精简文字、标准 / 极简卡片、三家图标、菜单项与菜单栏横条等，都是用户逐条拍板过的。改界面、菜单或菜单栏前先读 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md) 第一节「已确认的产品与 UI 设计约束」，不要回退；其中「不做用完时间预测」用户已明确否决过（`BL-017`）。
6. **应用名与标识**（`BL-021` 起）：「ACC 用量监测」（ACC Usage Monitor）、应用包 `ACC用量监测.app`、程序 `ACCUsageMonitor`、应用 ID `com.koolee.accusagemonitor`、偏好键前缀 `accUsageMonitor.`。旧 ID `com.koolee.usagemonitor` 只用于一次性设置搬家与开机自启残留清理。
