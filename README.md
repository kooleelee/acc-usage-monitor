<p align="center"><img src="docs/images/app-icon.png" width="128" alt="ACC 用量监测应用图标"></p>

# ACC 用量监测 — Mac 桌面小组件

简体中文 | [English](README.en.md)

一款轻量级原生 SwiftUI + AppKit macOS 桌面小组件，实时监测 **Codex**、**Claude Code** 与 **Antigravity** 的剩余额度与重置倒计时。名字里的 **ACC** 就是这三家的首字母（**A**ntigravity · **C**laude Code · **C**odex）。

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-snapshot-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/widget-snapshot-light.png">
  <img src="docs/images/widget-snapshot-light.png" width="682" alt="ACC 用量监测桌面小组件截图：标准卡片、极简卡片与菜单栏额度横条">
</picture>
</p>

<p align="center"><sub>左：标准卡片　右：极简卡片（上）与菜单栏额度横条（下）（演示数据，深浅外观跟随系统）</sub></p>

## 功能特性

- **三家官方本地数据源（免手动填 Cookie / Token）**
  - **Codex**：通过 `codex app-server --stdio` 的 `account/rateLimits/read` JSON-RPC 接口实时读取 5 小时与每周剩余额度、订阅计划及免费重置次数。
  - **Claude Code**：调用 Claude Code 官方命令行的本地命令 `claude -p "/usage"`（0 token，隔离运行：不加载用户设置/Hooks/插件/MCP、禁用工具、不保存会话）读取 5 小时、每周与 Sonnet/Opus 专项额度，套餐取自 `claude auth status --json`；登录与凭证续期完全由 Claude Code 自己负责，本应用不读取任何凭证、不访问钥匙串（Claude Code 登录有硬性到期日，到期后需运行 `claude auth login`；断网时 CLI 可能返回其 1 小时内的本地快照）。
  - **Antigravity**：通过 `agy usage --json` 实时读取 **Gemini** 的 5 小时及每周剩余额度与重置时间（样式与 Codex / Claude Code 对齐）。
- **可配置监控服务（零多余后台请求）**
  - 在菜单栏或小组件「监控服务」菜单中可按需开关任意服务组合（0/1/2/3）；停用后立即取消在途请求并彻底停止该服务的轮询与定时器。
- **一眼看清哪里要注意（C1 Liquid Glass 卡片）**
  - 颜色只按剩余百分比分五档：50% 以上不上色，低于 50% 数字变黄，低于 30% 整格变黄，低于 10% 整格变红，用完显示沙漏和多久恢复（精确到分钟，如 `2h28m`，菜单栏与极简卡片也一样）；每个格子只看自己的剩余量；刷新失败显示的旧数据是灰色虚线框。
  - 文字精简到最少：只有 `5小时 | 每周` 两个列标题与 `Codex` / `Claude` / `Agy`，更新时间与刷新按钮鼠标移上去才出现；套餐等信息放在悬停说明里。
  - 两种卡片样式（菜单「卡片样式」切换）：**标准**，或只有图标和数字的竖排**极简**小卡片。外观自动跟随 macOS 系统明暗模式，支持 **贴在桌面 / 始终置顶** 切换。
  - 顶部锚点坐标记忆，切出/恢复窗口位置自动贴边夹取且保护外接屏坐标。
- **低能耗与安全加固**
  - 菜单栏以「三家图标 + 5小时/每周」横条展示两个额度，按同样的五档上色；自适应倒计时定时器（0 / 600s / 60s，悬停时显示的更新时间随之走字）、额度重置后自动补刷一次、锁屏/息屏自动停表与唤醒自动补刷。
  - 环境变量白名单、路径 `..`/软链校验、子进程输出限长/超时/单飞、全面脱敏诊断与 `privacy: .private` 系统日志、目录 fd 钉扎缓存（`0700`/`0600`）与分组件 Hardened Runtime 签名。

## 系统要求与安装

- **系统**：macOS 14 及以上，**仅支持 Apple 芯片（M 系列）**。
- **至少装好并登录一个命令行工具**（本应用只读取它们给出的额度，不需要填写任何账号或密钥）：
  - Codex：`codex`（登录：`codex login`）
  - Claude Code：`claude`（登录：`claude auth login`）
  - Antigravity：`agy`
- **命令行要装在常用位置**：从「访达」或程序坞打开的应用读不到终端里的 PATH 设置，所以只会在这些位置查找：`/opt/homebrew/bin`、`/usr/local/bin`、`~/.local/bin`、`~/.cargo/bin`、`~/.npm-global/bin`、`~/.volta/bin`、`~/.asdf/shims`、`~/.local/share/mise/shims`、`~/Library/pnpm`、`~/.bun/bin`、nvm / fnm 管理的 Node 版本目录、`~/.claude/local`，以及 Antigravity 应用自带的目录。如果装在别处（例如 MacPorts 的 `/opt/local/bin`），对原生程序可以建一个软链：`ln -s "$(which codex)" ~/.local/bin/codex`（用 npm 安装的命令行不建议这样做，可能找不到 `node`）。
- 首次启动时只开启本机已安装的服务；没安装的服务在「监控服务」菜单里标为「（未安装）」。装好后，直接在「监控服务」里勾选它即可；也可以从菜单栏图标选「退出」再重新打开应用，让它自动识别（手动勾选过服务后以你的选择为准）。
- **代理**：如果在「系统设置 → 网络 → 代理」里设置了 HTTP / HTTPS 代理，查询时会自动沿用；自动代理配置（PAC）和 SOCKS 代理不会沿用，这种情况请在命令行工具自己的配置里设置代理。

### 安装步骤

1. 在 [Releases 页面](https://github.com/kooleelee/acc-usage-monitor/releases/latest) 下载 `ACCUsageMonitor-vX.Y.Z-macOS-arm64.zip`，双击解压，把「ACC用量监测」拖进「应用程序」文件夹。
2. **第一次打开**：本应用没有付费的 Apple 开发者签名，双击后系统会提示无法打开或无法验证（不同系统版本措辞不同），这是正常的：
   1. 在提示框点「完成」（macOS 14 上是「取消」），**不要**点「移到废纸篓」；
   2. 打开「系统设置 → 隐私与安全性」，在页面下方找到关于「ACC用量监测」已被阻止的提示，点「仍要打开」；再次弹出确认时继续点「仍要打开」，按提示输入开机密码；
   3. 之后再打开就不会再提示了。
3. 打开后桌面右上角会出现小组件，菜单栏会显示各服务的图标和「5小时/每周」剩余额度。
4. **菜单在哪**：点菜单栏上的额度横条、右键点小组件，或把鼠标移到小组件上、点右上角出现的「···」，都能打开同一套菜单（立即刷新、监控服务、卡片样式、窗口层级、自动刷新频率、退出等）。

## 构建、测试与运行

```bash
chmod +x scripts/build_app.sh scripts/release.sh
TMPDIR=/tmp ./scripts/build_app.sh
open dist/ACC用量监测.app
```

也可以将生成的 `dist/ACC用量监测.app` 拖入 `/Applications` 目录直接运行。

## 命令行自检数据源

```bash
./dist/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe
```

全部已启用数据源正常时返回退出码 `0`，任一失败返回 `1` 并打印脱敏诊断详情。

## 已知限制

- **Claude 断网时可能显示旧数据**：断网或被限流时，Claude Code 命令行会把 1 小时内的本地快照当作正常结果返回（输出中没有字段可以区分），小组件会显示为刚刚更新，按模型分的周额度也会暂时消失。
- **Claude 用量不足 1% 时显示为满额（100%）**：Claude Code 命令行对用量向下取整，真实用量低于 1% 时无法与满额区分。

## 隐私说明

- **本应用自己不联网**，不收集、不上传任何数据，也没有统计或埋点。额度数据全部来自你本机已登录的官方命令行：
  - Codex：`codex app-server --stdio`（只调用读取额度的接口）
  - Claude Code：`claude -p "/usage"`（本地命令，不消耗 token；如果某个 Claude Code 版本改成交给模型回答，应用会在发现后立即暂停自动查询，此时最多消耗一次）与 `claude auth status --json`（只解析登录状态和套餐，邮箱等字段不解析、不记录）
  - Antigravity：`agy usage --json`
- 这些命令行工具会像平时一样连接各自的官方服务器；本应用不改变它们的联网行为，只在查询时关闭 Claude Code 的错误报告与自动更新，以及 Antigravity 的自动更新。
- **不读取任何登录凭证**，不访问钥匙串，不需要填写账号、Cookie 或密钥（自 v1.3.0 起；更早的版本曾直接读取 Claude 凭证，详见 [CHANGELOG](CHANGELOG.md)）。
- 运行命令行时只传递白名单内的环境变量（如 `HOME`、`PATH`、代理设置），不会把你终端里的其他变量（例如各类 API 密钥）传过去。
- 本地只保存这些内容，都不含账号信息：额度缓存与单实例锁文件（`~/Library/Application Support/` 下本应用的目录，仅当前用户可读写）、界面设置（服务开关、刷新频率、窗口层级与位置，存在系统偏好设置里），以及查询 Claude 时使用的一个空的私有临时目录。
- 系统日志中的敏感内容标记为私有；错误信息展示前会去掉邮箱、路径中的用户名、令牌等信息。

## 参与贡献

欢迎提交问题与改进，详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

### 关于仓库里的 AI 协作文档

本项目由一位非技术产品负责人通过与 AI 编程助手对话完成开发与维护。`AGENTS.md`、`CLAUDE.md` 以及 `docs/` 下的操作手册、审计规范和需求池，是写给 AI 助手看的工作规则（会被 Codex、Claude Code、Antigravity 等工具自动读取）。普通使用者和贡献者不需要阅读它们；如果你也用 AI 助手参与开发，它们能让助手直接遵守本项目的构建、测试和安全约定。

## 许可证与声明

- 本项目使用 [MIT 许可证](LICENSE)。
- 本项目为个人开源作品，与 OpenAI、Anthropic、Google 没有任何关联；Codex、Claude、Claude Code、Gemini、Antigravity 是其各自所有者的商标。各服务的额度数据以官方为准。

## 文档导航

- **非技术负责人与交接说明书（首读）**：[docs/USER_GUIDE.md](docs/USER_GUIDE.md)
- **AI 自动加载总纲**：[AGENTS.md](AGENTS.md)（Antigravity / Codex）｜[CLAUDE.md](CLAUDE.md)（Claude Code）
- **AI 版本管理与迭代操作手册**：[docs/AGENT_PLAYBOOK.md](docs/AGENT_PLAYBOOK.md)
- **更新日志**：[CHANGELOG.md](CHANGELOG.md)
- **产品需求池（Backlog）**：[docs/BACKLOG.md](docs/BACKLOG.md)
- **Git / SemVer 技术参考**：[docs/RELEASE_WORKFLOW.md](docs/RELEASE_WORKFLOW.md)
- **三阶段审计规范（AI 自动读取）**：[docs/SWARM_AUDIT_PROMPT.md](docs/SWARM_AUDIT_PROMPT.md)
