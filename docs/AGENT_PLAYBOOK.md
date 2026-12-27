# AI 专属执行手册：版本管理、迭代开发与审计封板（Agent Playbook）

> 本文档面向接管本项目的 **AI Agent**（由根目录 [`AGENTS.md`](../AGENTS.md) 引用）。用户是非技术负责人，只用自然语言提出需求和确认效果；Git、构建、测试、审计、发版与回滚由 AI 按本手册完成。
>
> **写法约定（`BL-022`）**：本手册尽量写「目标、原因、完成标准」，只在顺序确实重要的地方（发版、回滚、同步公开仓库）列出步骤。每换一代模型，重新审视一次本手册与 [`AGENTS.md`](../AGENTS.md)：删掉新模型已不需要的规则（可用 Claude Code 的 `/doctor prompt-audit` 体检）。

---

## 一、仓库与核心文件地图

| 路径 | 职责 |
|---|---|
| `VERSION` | 单一语义化版本源（`MAJOR.MINOR.PATCH`，如 `1.1.0`） |
| `Resources/Info.plist` | 应用元数据模板（发布时由 `scripts/release.sh` 同步更新） |
| `CHANGELOG.md` | 正式版本变更记录 + `[Unreleased]` 待发布区 + `Known-Deferred` P2 清单 |
| `docs/BACKLOG.md` | 产品需求池（Backlog）：按 `BL-XXX` 记录待办需求、排期状态与发版归档 |
| `scripts/build_app.sh` | 全量 Swift Testing 单测 + Release 编译 + `strip -x` + `PlistBuddy` 注入版本/Build/Commit + 分组件 Hardened Runtime 签名 + `codesign --verify` |
| `scripts/acceptance.sh` | 一键验收（`BL-022`）：`build_app.sh` → `--probe` → 重启小组件 → 检查新崩溃日志，最后一行给出通过 / 失败及原因 |
| `scripts/release.sh` | 一键发布脚本（校验 `main` 干净与 `CHANGELOG.md` → 更新版本号 → 调 `build_app.sh` → 提交并打带注释 Tag `vX.Y.Z`） |
| `docs/SWARM_AUDIT_PROMPT.md` | V3 三阶段审计与收敛修复标准规范（AI 读取执行，不让用户复制） |
| `docs/USER_GUIDE.md` | 给非技术项目负责人与未来交接对象的白话使用手册 |
| `docs/RELEASE_WORKFLOW.md` | 底层 Git/SemVer 技术参考 |
| `CLAUDE.md` | Claude Code 自动加载入口（`@AGENTS.md`） |

### 核心源码架构速览（新开对话快速定位）

| 模块 / 文件 | 职责 |
|---|---|
| `Sources/ACCUsageMonitorCore/Models.swift` | 领域模型（`ProviderID`/`QuotaWindow`/`ProviderError`）、`Sanitizer` 全规则簇脱敏、`QuotaFormatter` |
| `Sources/ACCUsageMonitorCore/AppPreferences.swift` | `UserDefaults` 持久化偏好（窗口层级/刷新周期/`enabledProviders`/菜单栏开关/窗口顶锚点、多播观察者） |
| `Sources/ACCUsageMonitorCore/CLIEnvironment.swift` | 环境变量白名单、分阶段懒搜索 CLI、原始 `..` 拒绝与词法+规范化路径信任链 |
| `Sources/ACCUsageMonitorCore/ProcessRunner.swift` | 单线程 `Darwin.poll()` 子进程执行器与 `ProcessTerminationGuard` 生命周期收割 |
| `Sources/ACCUsageMonitorCore/CodexProvider.swift` | Codex 数据源（`codex app-server --stdio` JSON-RPC `account/rateLimits/read`） |
| `Sources/ACCUsageMonitorCore/ClaudeCodeProvider.swift` | Claude Code 数据源（官方命令行本地命令 `claude -p "/usage"` 隔离运行 + 文本解析、`claude auth status --json` 取套餐；单飞共享、取消不终止进程、模型调用防护暂停；不读凭证、不访问钥匙串；点击登录时运行官方 `claude auth login`，`BL-033`） |
| `Sources/ACCUsageMonitorCore/SignIn.swift` | 点一下直接登录的状态（等待 / 失败）、登录失效原因推断（`LoginEndReason`）与对应悬停文案（`BL-033`） |
| `Sources/ACCUsageMonitorCore/QuotaTrigger.swift` | 满额未倒计时触发计时的资格判定、状态与格子/菜单提示文案（`BL-034`） |
| `Sources/ACCUsageMonitorCore/AntigravityProvider.swift` | Antigravity 数据源（`agy usage --json` 解析 + glog 根因提取） |
| `Sources/ACCUsageMonitorCore/UsageCacheStore.swift` | 目录 fd 钉扎（`0700`/`0600`）、Schema 版本化、512KB 上限本地缓存 |
| `Sources/ACCUsageMonitorCore/UsageStore.swift` | `@MainActor @Observable` 状态编排、生成号防乱序、自适应 `clockTimer`、`refreshTimer`、OSLog `.private` 日志 |
| `Sources/ACCUsageMonitorCore/AppMenuModel.swift` | 菜单栏与小组件**共用的菜单清单**（条目、顺序、文案、勾选与可用状态只在此定义一次，`F-11`） |
| `Sources/ACCUsageMonitorCore/ProviderRegistry.swift` | 内置数据源唯一登记处（应用与 `--probe` 共用同一份服务列表与顺序，`V-08`） |
| `Sources/ACCUsageMonitorCore/WindowGeometry.swift` | 纯函数多屏可见区域夹取与右上角默认停靠计算 |
| `Sources/ACCUsageMonitor/main.swift` | `SingleInstanceGuard`（`O_EXLOCK` + `O_CLOEXEC`）、`AppDelegate`、四态休眠/锁屏/唤醒重试、菜单栏项 |
| `Sources/ACCUsageMonitor/DesktopWindow.swift` | `DesktopWidgetWindow`（borderless 非激活面板、5pt 显式拖拽、右缘贴靠锚点守卫）与 `WidgetUIState` |
| `Sources/ACCUsageMonitor/WidgetView.swift` | C1 macOS Liquid Glass 标准 / 极简卡片（**严禁 `@State`**、零 `GeometryReader`，固定列宽见 `CardMetrics`） |
| `Sources/ACCUsageMonitor/ProviderMarks.swift` | 三家自绘矢量图标（小组件 SwiftUI 形状 + 菜单栏横条 `MenuBarStripRenderer`） |
| `Sources/ACCUsageMonitorCore/QuotaPresentation.swift` | 五档颜色 `QuotaTier`、格子样式（档位 / 旧数据）、卡片样式与菜单栏横条数据（`BL-019`，有单测） |
| `Sources/ACCUsageMonitor/ProbeCommand.swift` | 命令行 `--probe` 自检入口（遵循已启用服务配置并输出脱敏诊断） |
| `Sources/ACCUsageMonitor/LegacyLaunchAtLoginCleanup.swift` | 清理旧版本遗留的开机自启登记（一次性迁移） |
| `scripts/render_screenshots.sh` | 重新生成说明书截图 `docs/images/widget-snapshot-{light,dark}.png`：用应用自己的视图代码 + 演示数据在屏幕外渲染深浅两张（`BL-028`）；改动卡片、极简卡片或菜单栏横条外观后运行一次并肉眼核对。随后由 `scripts/render_social_preview.swift` 合成 GitHub 社交预览图 `docs/images/social-preview.png`（`BL-029`）；这张图有变化时，提醒用户在 GitHub 网页 Settings → General → Social preview 重新上传（没有命令行接口） |
| `scripts/make_icon.swift` | 构建时生成应用图标 `AppIcon.icns`（由 `build_app.sh` 调用；先画 `.iconset` 再交给系统 `iconutil` 封装。改图标后用 `--png docs/images/app-icon.png 256` 同步说明书顶部图标） |
| `Tests/ACCUsageMonitorCoreTests/` | Swift Testing 单元测试：`ACCUsageMonitorCoreTests.swift`（示例回归，含真实子进程、脱敏与历次审计回归）+ `SignInTests.swift`（点击登录与失效原因，`BL-033`）+ `CountdownTriggerTests.swift`（满额短消息触发计时策略、三家命令与状态机，`BL-034`）+ 三个属性测试文件与工具 `PropertyTesting.swift`（见 `docs/PROPERTY_TESTS.md`）；测试数量以 `build_app.sh` 输出为准 |

### 已确认的产品与 UI 设计约束（用户逐条拍板，迭代时不要回退）
> 这一节是 UI 约定的唯一完整版本；`AGENTS.md` 只放指向这里的一句话。有意改动某条约定时（对应某个 `BL-XXX`），验收后同步改这里与 `README.md`。

- **双端统一菜单项**（两端都由 `AppMenuModel` 生成）：立即刷新、隐藏/显示桌面小组件、隐藏/显示菜单栏额度、监控服务、卡片样式、窗口层级、自动刷新频率、满额触发计时（`BL-034`，子菜单「仅手动触发 / 自动触发」，默认「仅手动触发」，主菜单项不放勾选避免撑宽菜单）、退出。
- **应用图标**（`BL-021`）：深夜蓝底三道同心弧（陶土橙 / 珍珠白 / 蓝紫渐变）+ 中心星光，只用配色呼应三家、不放商标；菜单栏隐藏额度或未选服务时显示同款单色标志 `AppMark`。
- **C1 macOS Liquid Glass 卡片（`BL-019` 改版）**：外观直接跟随 macOS 系统明暗；菜单「卡片样式」可选「标准 / 极简」（偏好键 `accUsageMonitor.cardStyle`，不复用旧 `displayMode`）。
  - **标准卡片**：表头只有 `5小时 | 每周` 两个列标题（上沿留白 14pt、距格子 9pt，不得再压紧）；每行 = 图标 + `Codex`/`Claude`/`Agy` + 两格；格内大号百分比 + **极简英文倒计时**（`4h 34m` / `3d 6h` / `Now`，没用过的满额不显示倒计时也不显示 `Full`；显示 100% 但窗口已开始时照常显示倒计时，`BL-032`）+ 3pt 底部进度线；Claude 的 Sonnet/Opus 等附加周额度按两格一行排在下方并带短名。核心百分比 `.fixedSize(horizontal: true, vertical: false).layoutPriority(2)`。
  - **极简卡片**：竖排，每行只有图标 + 两个数字 + 2pt 细线，偏低/告急数字垫黄/红底，用完显示沙漏 + 恢复倒计时，写法与标准卡片完全一致、只去掉空格（`45m` / `2h28m` / `3d15h`，`BL-024` 起；原「单单位向上取整」会把 2h28m 显示成 `3h`，用户否决）；某列有格子用完时整列从 40pt 加宽到 68pt（最长 `⌛23h59m` 实测 66.5pt），各行保持对齐，恢复后缩回。有旧数据但刷新失败时数字变灰，服务图标右下角挂小 ⚠ 角标（`overlay`，不得改变行宽行高），点图标重试、未登录时复制登录命令（Claude 改为直接登录，见下）；没有数据时按原因显示与标准卡片异常条同一套小图标（`B19-MINI`）。整张卡片不加悬停说明（会盖住各格自己的说明，`B20-MINIHELP`），每家「多久前更新」与套餐写在图标的悬停说明里。
  - **五档颜色只看剩余百分比，不要加回“预计用完时间/节奏”预测**（用户明确否决：用量不均匀无法准确预测，`BL-017` 已取消）：≥50% 不上色；<50% 只把数字与进度线变黄；<30% 整格黄；<10% 整格红；0% 红色沙漏 + 多久恢复。**每格只看自己的剩余量，格子之间互不影响**（`BL-023` 取消了“每周告急时 5 小时格变淡”：灰色只留给旧数据，避免含义混淆）；刷新失败显示旧数据时整格灰色虚线框。
  - **文字精简到极限**：不再有「剩余额度」标题、底栏、套餐/重置次数徽章（改放服务名悬停说明）；更新时间与刷新/「···」按钮只在鼠标悬停（或正在刷新）时出现在「每周」标题右侧。所有列宽固定并按最长内容（`100%`、`23h 59m`、`6d 23h`、`59分钟前`）量过，**任何文字不得换行或溢出**；改动布局后须用深浅两种外观、含用完/旧数据/未登录/附加窗口等极端状态截图核对。
- **Claude 登录失效时点一下直接登录**（`BL-033`）：标准卡片异常条的「登录」按钮、有旧数据时的整个「图标 + Claude + ⚠」、极简卡片图标、菜单栏下拉的异常行，点击都由官方命令行打开浏览器登录；等待时显示「登录中…」/「…」图标（不用沙漏，沙漏只表示用完），失败后才出现「复制登录命令」作后备。短标题区分「已到期 / 已失效 / 未登录」，原因放悬停说明。**不做到期前提醒**（用户两次否决，`D-03`）。Codex / Antigravity 仍为复制命令，要扩展须先实测其登录命令能否无终端运行。
- **满额未倒计时时短消息触发计时**（`BL-034`）：三家服务均支持，受菜单子菜单「满额触发计时 → 仅手动触发 / 自动触发」（默认「仅手动触发」，偏好键 `accUsageMonitor.autoTriggerCountdown`）控制自动触发，并随时支持点击手动触发（标准卡片满额未倒计时的 5 小时格、极简卡片 5 小时格、菜单栏下拉对应行）。资格为「主分组 5 小时额度 100% 且 `.untouched`、无刷新错误、且主每周额度未用完（>0%）」。小组件平时外观零新增图标/按钮，仅在鼠标悬停标准卡片 5 小时格时在右侧空白处显示「触发计时」，触发中/已触发/失败分别显示「触发中… / 已触发 / 触发失败」（均在 100pt 内无溢出）；自动触发带 30 分钟持久化冷却与 5 分钟后确认补刷。**熄屏/锁屏规则**：开启「自动触发」时，显示器熄屏或锁屏期间仅暂停界面时钟与玻璃背景，后台自动刷新与自动触发保持运行（仅系统真正休眠或退出用户会话时暂停）；切回「仅手动触发」则恢复熄屏/锁屏即停刷（策略见 `EnvironmentActivityPolicy`）。
- **三家单行卡片对齐与图标**：**Antigravity** 仅保留 `Gemini` 单行额度（彻底移除 `Claude/GPT` 展示与业务逻辑），菜单栏下拉与桌面小组件均与 Codex、Claude Code 保持单行对齐样式；**服务/分组旁不加 `info.circle` 信息图标或展开模型列表**（用户要求极简）。三家图标为自绘矢量（Codex 六环绳结、Claude 不等长光芒、Gemini 蓝紫渐变内凹四角星），菜单栏与极简卡片没有文字，只靠图标区分，改图标须保证 13pt 下仍一眼可辨。
- **菜单栏图标横条**（`BL-019` 取代 `Codex XX% · Claude XX% · Agy XX%` 文字前缀）：每个已启用服务显示「图标 + 5小时/每周」两个数字，按五档上色（深浅菜单栏均用动态颜色），用完显示沙漏 + 恢复倒计时（与极简卡片同一写法 `2h28m`，随每分钟时钟更新，`BL-024`），读取失败显示 `!`；悬停说明逐行写全服务名与两个额度。关闭「显示菜单栏额度」时只留图标。未选择任何服务时横条为空，菜单栏显示 `UsageStore.noServiceSelectedText`（「未选择服务」，只在 Core 定义一处；菜单、状态行、小组件与悬停提示的零服务文案也都用它，`B20-WORDING` 起不再有「已暂停」「未选择监控服务」等其他说法）。悬停说明与读屏标签每次状态回调都要比较后更新，不能只跟横条的去重 key 走。
- **服务开关与刷新状态语义**：停用任意服务后，不仅隐藏 UI，还要同步取消在途请求并彻底停止该服务的后台请求与无效定时器（唯一例外：已在运行的 Claude 查询——`/usage` 及其后紧接的一次本地 `auth status`——不强制终止以免打断凭证续期，仅丢弃其结果，`BL-015`）；支持 0/1/2/3 全部组合，且 3 项全选后「全部开启」自动打钩并可再次点击反选全关；菜单栏与小组件菜单选项保持统一（两端都由 `AppMenuModel` 生成，增删菜单项只改这一处；`BL-019` 新增「卡片样式 → 标准 / 极简」，位于「窗口层级」之前）；刷新按钮保留同色原地转圈并整圈起止对齐。

### 本机环境实情与性能基线（防后续误修）
- **命令行安装位置**（2026-12-24 换电脑后核对）：本机没有 Homebrew，`claude`、`codex`、`agy` 都在 `~/.local/bin`；其中 `claude` 与 `codex` 是软链，分别指向 `~/.local/share/claude/versions/` 与 `~/.codex/packages/standalone/` 下的实际版本。
- **目录权限兼容（为其他用户保留，本机测不到）**：Homebrew 的 `/opt/homebrew/bin` 为 `0775`（`admin` 组 gid=80），旧电脑和不少用户的 `codex` 与 `agy` 由它安装（Caskroom 软链）。路径安全校验不能强制要求 `0700` 或拒绝 `gid == 80`（wheel/admin），否则会误杀 Homebrew 装的命令行。
- **性能参照（`BL-020` 实测，`BL-028` 复测，均在 2026-12-24 换电脑之前的旧电脑上；本机当天 4 次 `--probe`：`codex` 1.4–1.9 秒、`claude` 1.8–2.9 秒、`agy` 5.6–6.8 秒）**：一次刷新约 7–9 秒，瓶颈在三家命令行本身（`agy` 7–9 秒、偶发 17–24 秒；`codex` 1.5–2.5 秒；`claude` 应用内 2.5–5 秒出完整答案（终端里 0.5–0.8 秒，差距原因未查明）、之后约 1 秒才退出，`BL-028` 起一小时内读过套餐就不再等它退出）。`--probe` 每行带耗时，可直接对比；**不要**给 Claude 设 `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` / `DISABLE_TELEMETRY` 提速，那会让 `/usage` 只读本地旧快照（有回归断言）；空闲 2 分钟约 80 ms CPU、内存约 24 MB；零 `acceptsMouseMovedEvents`、零 `GeometryReader`。改动后若明显变差再排查。
- **`v1.3.2` 起时钟节奏变化（有意为之，非回退）**：`BL-016` 让小组件显示相对更新时间（`BL-019` 去掉底栏后改在悬停时显示于「每周」标题右侧），只要小组件可见或菜单栏显示额度（后者 `BL-024` 起，菜单栏倒计时与悬停说明随时钟更新）且有数据，`clockTimer` 就按数据新旧保持 60s（1 小时内）/ 600s 唤醒；仅在无数据或无服务启用时为 0 次唤醒。另有一个一次性重置补刷新定时器（`F-08`），只在自动刷新活跃时存在。

- **`v1.5.0` 复盘教训（防同类回归）**：
  - **脱敏只在边界做一次**：错误文本一律以原文交给 `ProviderError.classifyFailure` 判断类型，只在 `ProviderError.init` 里全文脱敏后再截断。上游预先脱敏会把 `invalid_grant` / `expired` 等关键词打码，登录问题被误判为「读取失败」（`RR-SEC-01`）；`Sanitizer` 也不保证重复执行结果不变（`RR-SEC-02`）。
  - **文字溢出要实测，不靠估算**：改动卡片文字、倒计时格式或截断规则时，用 `NSFont` 精确测量最坏组合（长名称 + 两位数百分比 + 最长倒计时），并在屏幕外渲染真实 `WidgetView` 的深浅两种外观截图核对；按取整宽度估算会把余量算错（`RR-UX-01`）。
  - **临时文件随手清**：离线渲染或测试需要临时偏好时，用临时文件夹里的绝对路径作 suite 名（单元测试统一用 `TestDefaults`），结束后整体删除文件夹；普通名字的 suite 即使 `removePersistentDomain` 再删 plist，系统偏好服务稍后仍会写回空文件（`NEW-1`）。临时目录同样用完即删。

---

## 二、日常开发：目标与完成标准

### 开工
- **为什么切分支**：让未验收的改动不进 `main`，出问题能整枝丢弃。在 `main` 且工作区干净时，从 `main` 切出 `feat/` `fix/` `perf/` `docs/` + 英文短名的分支；已在同一版本未合并的开发分支上时直接继续。
- 工作区有上轮未提交的改动时，先向用户说明，问清是并入当前分支还是先提交；不用 `git reset --hard` 之类会丢改动的命令。
- 对应 `docs/BACKLOG.md` 的 `BL-XXX` 开工时标 `进行中`。

### 完成标准（全部满足才算做完）
1. **验收脚本通过**：
   ```bash
   TMPDIR=/tmp ./scripts/acceptance.sh
   ```
   它依次跑全部单元测试 + Release 编译 + 签名校验、`--probe`（各已启用服务读到真实额度）、重启桌面小组件、检查新崩溃日志，失败时最后一行说明哪一步、为什么。`--probe` 需要网络，重启小组件需要宿主机权限；只想离线跑单测与签名时用 `TMPDIR=/tmp ./scripts/build_app.sh`。另外看一眼编译输出，不要新增 Swift 编译告警。
2. **有回归测试**：修缺陷时补能复现原问题的测试；`@Test` 标题里承诺的行为，测试体里都要有断言。
3. **记录已更新**：`CHANGELOG.md` 的 `## [Unreleased]` 写一笔面向用户的说明；对应 `BL-XXX` 标 `待验收`。有意改动既有 UI / 产品约定时，同步改本手册第一节与 `README.md`。
4. **已提交**：按 Conventional Commits（`feat:` / `fix:` / `perf:` / `security:` / `test:` / `docs:`）在功能分支提交，`git status` 干净；`dist/`、`.build/`、`.DS_Store` 与凭据文件不进仓库（构建产物与密钥不该进版本历史）。

### 按场景参考的经验清单
改到下列领域时，读 [`docs/SWARM_AUDIT_PROMPT.md`](SWARM_AUDIT_PROMPT.md) 第二节对应条目——都是本项目真实踩过的坑：子进程读写循环与超时、异步桥接（Continuation）、脱敏规则、窄卡片布局与字宽、窗口位置与外接屏。不涉及这些领域的改动不必逐条自检，以完成标准为准。

---

## 三、三句审计口令（Antigravity / Claude Code / Codex 通用）

用户不用复制 `docs/SWARM_AUDIT_PROMPT.md`，说口令即可。各口令的目标、定级标尺与产出见该文件对应章节；执行前一并读 `CHANGELOG.md` 的 `Known-Deferred` 清单。

- **怎么分工由 AI 决定**：按改动范围和各部分需要的上下文决定是否并行、分几路（例如按数据源 / 界面 / 脚本与构建分），小范围改动一个人看完即可。不要为了凑角色而分工——固定角色会重复查同样的代码，只增加成本。
- **保留一次独立核验**：结论交付前，由没参与审查的一方逐条核对（行号、代码语义、触发路径、严重度），涉及脱敏或窄卡片字宽的结论要实测，过滤误报与夸大。
- **工具差异**：Antigravity 用原生 `swarm` 工具 + `swarm_pane` 技能（需 `/swarm` 前缀）；Claude Code / Codex 用各自的子代理，环境没有子代理时顺序完成并单独做核验。
- **权限**：审计与复审只读，结束时确认 `git status` 没有新改动。`build_app.sh` 可在沙箱内离线跑；`--probe`（联网）与重启小组件需要宿主机权限。

| 口令 | 完成时交付 |
|---|---|
| `全量审计`（阶段一） | 去重、经核验的 P0/P1/P2 清单（含证据与修复建议），以及每条原始发现的下落（确认 / 部分确认 / 驳回） |
| `开始收敛修复`（阶段二） | 修完全部 P0/P1（及零风险高收益 P2），满足上面的完成标准，更新 `Known-Deferred` 清单 |
| `增量复审`（阶段三，基于 `git diff main...HEAD`） | **PASS**：告诉用户可以说“发布新版本”；**BLOCK**：列出阻断项，用户回复“修完封板 / do it”后只补修这些项并验收，不再开新一轮全量审计 |

---

## 四、自动发版流程（当用户说“发布新版本”/“封板发版”时）

### 1. 自动判断 SemVer 升级级别（无需让用户背概念）
- 仅含 Bug 修复 / 安全补修 / 微调 → **`patch`**（如 `1.1.0` → `1.1.1`）
- 含新功能 / 新数据源 / UI 改版 / 明显性能优化 → **`minor`**（如 `1.1.0` → `1.2.0`）
- 含不兼容的配置/缓存结构大改 → **`major`**（如 `1.1.0` → `2.0.0`）
- **`minor` / `major`（改第一位或第二位版本号）必须先向用户说明拟定版本号与原因并等待确认**（如“本次包含新功能，建议发布 `v1.4.0`”），即使用户已说“发版”；**`patch` 由 AI 自行决定**，用户授权发版后可直接执行。

### 2. 发版操作步骤
1. 检查当前分支与工作区：确保所有改动已提交；若在功能分支上，合并回 `main`：
   ```bash
   git checkout main
   git merge --no-ff <branch-name> -m "merge: <简述>"
   ```
2. 整理 `CHANGELOG.md` 与 `docs/BACKLOG.md`：将 `## [Unreleased]` 下的本轮条目归档到 `## [X.Y.Z] - YYYY-MM-DD`（保留 `Known-Deferred` 区块在 `## [Unreleased]` 下），将本轮已完成的 `BL-XXX` 需求在 `docs/BACKLOG.md` 中标记为 `已完成`、填入 `vX.Y.Z` 与日期并移入归档表（AI 无法自测且用户尚未确认的验收点，如第三方截图工具、系统手势，在归档行备注「待实机确认」，确认后删除备注）；若功能说明有变则同步更新 `README.md`，提交：
   ```bash
   git add CHANGELOG.md docs/BACKLOG.md README.md
   git commit -m "docs: 整理 vX.Y.Z 更新日志"
   ```
3. 先试跑 dry-run 确认无误，再正式执行发布脚本：
   ```bash
   ./scripts/release.sh <patch|minor|major> --dry-run
   ./scripts/release.sh <patch|minor|major>
   ```
   （脚本会自动更新 `VERSION` 与 `Resources/Info.plist`、运行全量单测 + Release 构建 + 代码签名校验、创建 `chore(release): vX.Y.Z` 提交与带注释 Tag `vX.Y.Z`。）
4. 重启最新版 `dist/ACC用量监测.app`，运行 `--probe` 与 `pgrep -fl ACCUsageMonitor` 确认新版本正常运行。
5. （可选）已合并的本地旧功能分支可删除 `git branch -d <branch-name>` 保持整洁。不经用户明确要求不执行 `git push`（推送就是对外发布，撤不回来）。
6. **同步到公开仓库（仅当用户明确说“发布到 GitHub”/“同步到 GitHub”时）**：公开仓库 [kooleelee/acc-usage-monitor](https://github.com/kooleelee/acc-usage-monitor) 只包含「当前代码快照」提交，**不能**把本地仓库加为它的远端、推送本地 `main` 或旧标签（`v1.1.0`、`v1.2.0` 的历史含已删除的读取 Claude 凭证代码，见 `BL-009`）。做法：
   ```bash
   # 在会话临时目录里操作；需要 gh 且已登录 kooleelee。先用 gh auth status 确认：
   # 本机已装在 ~/.local/bin/gh（2026-12-24）；登录失效时由用户本人在浏览器授权，AI 可在后台运行
   # gh auth login -h github.com -p https --web 并把一次性验证码告诉用户
   gh repo clone kooleelee/acc-usage-monitor <tmp>/public && cd <tmp>/public
   git rm -rq . && git -C <本仓库> archive vX.Y.Z | tar -x -C .
   git add -A && git -c user.name=koolee -c user.email=32923434+kooleelee@users.noreply.github.com commit -m "release: vX.Y.Z"
   git tag -a vX.Y.Z -m "vX.Y.Z"
   # 本机没有把 gh 设成 Git 的全局登录方式，推送时临时指定
   git -c credential.helper= -c credential.helper='!gh auth git-credential' push --atomic origin main vX.Y.Z
   gh release create vX.Y.Z <本仓库>/dist/ACCUsageMonitor-vX.Y.Z-macOS-arm64.zip --repo kooleelee/acc-usage-monitor --title vX.Y.Z --notes-file <按下面写法写的发版说明>
   ```
   推送前先扫描快照：不得含密钥、真实邮箱或本机路径（`/Users/<真实用户名>`）。提交作者只用 GitHub 的 noreply 邮箱。
   - **发版说明不照抄 `CHANGELOG.md`**（`BL-029`）：更新日志是给维护者的完整记录，下载的人只关心和自己有关的变化。写 3–4 条中文要点（只写用户能感知的变化，不写 `BL-XXX` / 审计编号、测试项数、内部脚本名），再写 1–3 行英文摘要。格式：
     ```markdown
     ### 更新内容
     - …

     ### English
     - …
     ```
   - **不手抄 SHA-256**：GitHub 会在下载包旁自动显示校验值。上传后核对它与 `release.sh` 打印的值一致：`gh api repos/kooleelee/acc-usage-monitor/releases/tags/vX.Y.Z --jq '.assets[].digest'`。

---

## 五、自动回滚流程（当用户说“回滚到上一版”/“新版本有问题退回去”时）

1. 先查看已有版本标签：`git tag -l --sort=-v:refname`
2. 如有未提交改动，先 `git stash push -u -m "pre-rollback-backup"` 妥善备份，绝不丢代码。
3. 切出临时回滚构建或按用户意图执行：
   - **仅临时恢复旧版应用运行**（保留 `main` 后续代码以便继续修）：
     ```bash
     git checkout <target-tag>
     TMPDIR=/tmp ./scripts/build_app.sh --skip-tests
     # 重启 dist/ACC用量监测.app 并确认运行后，切回原分支
     git checkout main
     ```
     `v1.5.1` 及更早的标签构建出的是旧名 `dist/AI用量监测.app`、旧应用 ID `com.koolee.usagemonitor`：它和新版的单实例锁、设置与缓存互不相通，先 `pkill -x ACCUsageMonitor` 退出新版再打开旧版，恢复新版前先 `pkill -x UsageMonitor`，否则两个小组件会同时运行。`v1.2.0` 及更早还会直接读取 Claude 凭证（`BL-009`），回滚前先向用户说明。
   - **彻底撤销 `main` 上某次问题提交**：优先用 `git revert <commit>`（保留可追溯历史，不重写公开历史）。
4. 重启桌面小组件并向用户确认旧版已恢复正常。
