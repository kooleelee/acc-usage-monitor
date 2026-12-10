# AI 专属执行手册：版本管理、迭代开发与审计封板（Agent Playbook）

> 本文档面向接管本项目的 **AI Agent**（由根目录 [`AGENTS.md`](../AGENTS.md) 引用）。用户是非技术负责人，只用自然语言提出需求和确认效果；AI 必须严格按本手册自动完成全部 Git、构建、测试、审计、发版与回滚动作。

---

## 一、仓库与核心文件地图

| 路径 | 职责 |
|---|---|
| `VERSION` | 单一语义化版本源（`MAJOR.MINOR.PATCH`，如 `1.1.0`） |
| `Resources/Info.plist` | 应用元数据模板（发布时由 `scripts/release.sh` 同步更新） |
| `CHANGELOG.md` | 正式版本变更记录 + `[Unreleased]` 待发布区 + `Known-Deferred` P2 清单 |
| `docs/BACKLOG.md` | 产品需求池（Backlog）：按 `BL-XXX` 记录待办需求、排期状态与发版归档 |
| `scripts/build_app.sh` | 全量 Swift Testing 单测 + Release 编译 + `strip -x` + `PlistBuddy` 注入版本/Build/Commit + 分组件 Hardened Runtime 签名 + `codesign --verify` |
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
| `Sources/ACCUsageMonitorCore/ClaudeCodeProvider.swift` | Claude Code 数据源（官方命令行本地命令 `claude -p "/usage"` 隔离运行 + 文本解析、`claude auth status --json` 取套餐；单飞共享、取消不终止进程、模型调用防护暂停；不读凭证、不访问钥匙串） |
| `Sources/ACCUsageMonitorCore/AntigravityProvider.swift` | Antigravity 数据源（`agy usage --json` 解析 + glog 根因提取） |
| `Sources/ACCUsageMonitorCore/UsageCacheStore.swift` | 目录 fd 钉扎（`0700`/`0600`）、Schema 版本化、512KB 上限本地缓存 |
| `Sources/ACCUsageMonitorCore/UsageStore.swift` | `@MainActor @Observable` 状态编排、生成号防乱序、自适应 `clockTimer`、`refreshTimer`、OSLog `.private` 日志 |
| `Sources/ACCUsageMonitorCore/AppMenuModel.swift` | 菜单栏与小组件**共用的菜单清单**（条目、顺序、文案、勾选与可用状态只在此定义一次，`F-11`） |
| `Sources/ACCUsageMonitorCore/ProviderRegistry.swift` | 内置数据源唯一登记处（应用与 `--probe` 共用同一份服务列表与顺序，`V-08`） |
| `Sources/ACCUsageMonitorCore/WindowGeometry.swift` | 纯函数多屏可见区域夹取与右上角默认停靠计算 |
| `Sources/ACCUsageMonitor/main.swift` | `SingleInstanceGuard`（`O_EXLOCK|O_CLOEXEC`）、`AppDelegate`、四态休眠/锁屏/唤醒重试、菜单栏项 |
| `Sources/ACCUsageMonitor/DesktopWindow.swift` | `DesktopWidgetWindow`（borderless 非激活面板、5pt 显式拖拽、右缘贴靠锚点守卫）与 `WidgetUIState` |
| `Sources/ACCUsageMonitor/WidgetView.swift` | C1 macOS Liquid Glass 标准 / 极简卡片（**严禁 `@State`**、零 `GeometryReader`，固定列宽见 `CardMetrics`） |
| `Sources/ACCUsageMonitor/ProviderMarks.swift` | 三家自绘矢量图标（小组件 SwiftUI 形状 + 菜单栏横条 `MenuBarStripRenderer`） |
| `Sources/ACCUsageMonitorCore/QuotaPresentation.swift` | 五档颜色 `QuotaTier`、格子样式（被卡住 / 旧数据）、卡片样式与菜单栏横条数据（`BL-019`，有单测） |
| `Sources/ACCUsageMonitor/ProbeCommand.swift` | 命令行 `--probe` 自检入口（遵循已启用服务配置并输出脱敏诊断） |
| `Sources/ACCUsageMonitor/LegacyLaunchAtLoginCleanup.swift` | 清理旧版本遗留的开机自启登记（一次性迁移） |
| `scripts/make_icon.swift` | 构建时生成应用图标 `AppIcon.icns`（由 `build_app.sh` 调用；先画 `.iconset` 再交给系统 `iconutil` 封装。改图标后用 `--png docs/images/app-icon.png 256` 同步说明书顶部图标） |
| `Tests/ACCUsageMonitorCoreTests/ACCUsageMonitorCoreTests.swift` | 全量 Swift Testing 单元测试套件（95 项，含真实子进程、脱敏、BL-001/003/004/010/012/015 与全量审计 F-02～F-05 回归） |

### 已确认的产品与 UI 设计约束（迭代时严禁回退）
- **C1 macOS Liquid Glass 卡片（`BL-019` 改版）**：外观直接跟随 macOS 系统明暗；菜单「卡片样式」可选「标准 / 极简」（偏好键 `accUsageMonitor.cardStyle`，不复用旧 `displayMode`）。
  - **标准卡片**：表头只有 `5小时 | 每周` 两个列标题（上沿留白 14pt、距格子 9pt，不得再压紧）；每行 = 图标 + `Codex`/`Claude`/`Agy` + 两格；格内大号百分比 + **极简英文倒计时**（`4h 34m` / `3d 6h` / `Now`，满额不显示倒计时也不显示 `Full`）+ 3pt 底部进度线；Claude 的 Sonnet/Opus 等附加周额度按两格一行排在下方并带短名。核心百分比 `.fixedSize(horizontal: true, vertical: false).layoutPriority(2)`。
  - **极简卡片**：竖排，每行只有图标 + 两个数字 + 2pt 细线，偏低/告急数字垫黄/红底，用完显示沙漏 + `2h`/`45m`/`3d`（向上取整，恢复时间只会多报不会少报）。
  - **五档颜色只看剩余百分比，严禁加回“预计用完时间/节奏”预测**（用户明确否决：用量不均匀无法准确预测，`BL-017` 已取消）：≥50% 不上色；<50% 只把数字与进度线变黄；<30% 整格黄；<10% 整格红；0% 红色沙漏 + 多久恢复。同服务**主「每周」窗口**（组内第一个非 5 小时窗口）<10% 时，5 小时格变淡（“被卡住”，分模型周额度不参与）；刷新失败显示旧数据时整格灰色虚线框。
  - **文字精简到极限**：不再有「剩余额度」标题、底栏、套餐/重置次数徽章（改放服务名悬停说明）；更新时间与刷新/「···」按钮只在鼠标悬停（或正在刷新）时出现在「每周」标题右侧。所有列宽固定并按最长内容（`100%`、`23h 59m`、`6d 23h`、`59分钟前`）量过，**任何文字不得换行或溢出**；改动布局后须用深浅两种外观、含用完/旧数据/未登录/附加窗口等极端状态截图核对。
- **三家单行卡片对齐与图标**：**Antigravity** 仅保留 `Gemini` 单行额度（彻底移除 `Claude/GPT` 展示与业务逻辑），菜单栏下拉与桌面小组件均与 Codex、Claude Code 保持单行对齐样式；**严禁在服务/分组旁添加 `info.circle` 信息图标或展开模型列表**。三家图标为自绘矢量（Codex 六环绳结、Claude 不等长光芒、Gemini 蓝紫渐变内凹四角星），菜单栏与极简卡片没有文字，只靠图标区分，改图标须保证 13pt 下仍一眼可辨。
- **菜单栏图标横条**（`BL-019` 取代 `Codex XX% · Claude XX% · Agy XX%` 文字前缀）：每个已启用服务显示「图标 + 5小时/每周」两个数字，按五档上色（深浅菜单栏均用动态颜色），用完显示沙漏 + 恢复时间，读取失败显示 `!`；悬停说明逐行写全服务名与两个额度。关闭「显示菜单栏额度」时只留图标。未选择任何服务时横条为空，菜单栏显示 `UsageStore.pausedMenuBarText`（「已暂停」，只在 Core 定义一处）。悬停说明与读屏标签每次状态回调都要比较后更新，不能只跟横条的去重 key 走。
- **服务开关与刷新状态语义**：停用任意服务后，不仅隐藏 UI，必须同步取消在途请求并彻底停止该服务的后台请求与无效定时器（唯一例外：已在运行的 Claude 查询——`/usage` 及其后紧接的一次本地 `auth status`——不强制终止以免打断凭证续期，仅丢弃其结果，`BL-015`）；支持 0/1/2/3 全部组合，且 3 项全选后「全部开启」自动打钩并可再次点击反选全关；菜单栏与小组件菜单选项保持统一（两端都由 `AppMenuModel` 生成，增删菜单项只改这一处；`BL-019` 新增「卡片样式 → 标准 / 极简」，位于「窗口层级」之前）；刷新按钮保留同色原地转圈并整圈起止对齐。

### 本机环境实情与性能基线（防后续误修）
- **目录权限兼容红线**：本机 `/opt/homebrew/bin` 为 `0775`（`admin` 组 gid=80，承载 `codex` 与 `agy` Homebrew Caskroom 软链）——任何路径安全校验改动都**不得**强制要求 `0700` 或拒绝 `gid == 80`（wheel/admin）导致误杀 Homebrew CLI。
- **`v1.1.0` 实测性能基线**：Release 裁剪后体积约 `1.1 MB`（`strip -x`），桌面运行常驻内存 RSS 约 `91.8 MB`，自适应 `clockTimer`（0 / 600s / 60s），零 `acceptsMouseMovedEvents`、零 `GeometryReader`、51 项单元测试约 `1.2s` 全通。后续迭代如出现明显回退须排查。
- **`v1.3.2` 起时钟节奏变化（有意为之，非回退）**：`BL-016` 让小组件底栏显示相对时间，只要小组件可见且有数据，`clockTimer` 就按数据新旧保持 60s（1 小时内）/ 600s 唤醒；仅在无数据或无服务启用时为 0 次唤醒。另有一个一次性重置补刷新定时器（`F-08`），只在自动刷新活跃时存在。

- **`v1.5.0` 复盘教训（防同类回归）**：
  - **脱敏只在边界做一次**：错误文本一律以原文交给 `ProviderError.classifyFailure` 判断类型，只在 `ProviderError.init` 里全文脱敏后再截断。上游预先脱敏会把 `invalid_grant` / `expired` 等关键词打码，登录问题被误判为「读取失败」（`RR-SEC-01`）；`Sanitizer` 也不保证重复执行结果不变（`RR-SEC-02`）。
  - **文字溢出要实测，不靠估算**：改动卡片文字、倒计时格式或截断规则时，用 `NSFont` 精确测量最坏组合（长名称 + 两位数百分比 + 最长倒计时），并在屏幕外渲染真实 `WidgetView` 的深浅两种外观截图核对；按取整宽度估算会把余量算错（`RR-UX-01`）。
  - **临时文件随手清**：离线渲染或测试需要临时偏好时，用临时文件夹里的绝对路径作 suite 名（单元测试统一用 `TestDefaults`），结束后整体删除文件夹；普通名字的 suite 即使 `removePersistentDomain` 再删 plist，系统偏好服务稍后仍会写回空文件（`NEW-1`）。临时目录同样用完即删。

---

## 二、每次新需求/迭代的标准执行 SOP

### Step 1：开工前自动切分支（Git 隔离保护）
收到用户的**新功能需求**、**样式改版**、**性能优化**或**缺陷修复**时：
1. 先查看当前分支与工作区（在项目根目录 `ACC用量监测` 下执行）：
   ```bash
   git status --short --branch
   ```
2. 若当前位于 `main` 且工作区干净，自动从 `main` 切出短生命周期分支：
   - 新功能：`git checkout -b feat/<english-slug>`
   - 修 Bug：`git checkout -b fix/<english-slug>`
   - 性能优化：`git checkout -b perf/<english-slug>`
   - 文档/流程：`git checkout -b docs/<english-slug>`
3. 若当前已在同一版本尚未合并的开发分支上继续迭代，则直接在该分支继续开发。
4. 若工作区存在上轮未提交的临时改动，先向用户简短说明并确认是继续合并到当前分支还是先暂存提交，**严禁执行破坏性 `git reset --hard` 丢弃用户改动**。
5. 若本次工作对应 `docs/BACKLOG.md` 中的某条或多条 `BL-XXX` 需求，开工时同步将其状态更新为 `进行中`。

### Step 2：实现改动并执行端到端验收
写完代码、跑验收之前，先按 [`docs/SWARM_AUDIT_PROMPT.md`](SWARM_AUDIT_PROMPT.md) 第二节护栏 1–4 自检（日常开发同样适用，不必等审计口令）。

每次完成代码改动后，**自动**执行完整闭环验收（不要等用户提醒）：
1. **单元测试 + Release 构建 + 代码签名校验**（沙箱内运行）：
   ```bash
   TMPDIR=/tmp ./scripts/build_app.sh
   ```
   - 必须保证：全部 Swift Testing 用例 100% 通过、Debug/Release 零新增 Swift 编译告警、`codesign --verify --strict --verbose=2` 返回 `valid on disk`。
2. **实机数据源探活**（需要网络，单独提权执行）：
   ```bash
   ./dist/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe
   ```
   - 验证退出码为 `0` 且各已启用服务返回真实数据。
3. **重启桌面小组件并检查崩溃日志**（单独提权执行）：
   ```bash
   pkill -x ACCUsageMonitor 2>/dev/null || true; sleep 0.4; open ./dist/ACC用量监测.app; sleep 1.2; pgrep -fl ACCUsageMonitor
   ls -lt ~/Library/Logs/DiagnosticReports/ | grep -i ACCUsageMonitor | head -n 5 || true
   ```
4. **同步更新记录并提交分支**：
   - 将本次面向用户的变更简要写入 `CHANGELOG.md` 的 `## [Unreleased]` 区块；
   - 若对应 `docs/BACKLOG.md` 中的 `BL-XXX` 需求，将其状态更新为 `待验收`（若该需求有意变更既有 UI/产品约定，同步更新 `AGENTS.md`、本手册与 `README.md` 的对应约束）；
   - 按 Conventional Commits 规范在功能分支提交（`feat:` / `fix:` / `perf:` / `security:` / `test:` / `docs:`），确保 `git status` 干净；
   - **绝对不提交** `dist/`、`.build/`、`.DS_Store` 或任何凭据文件。

---

## 三、三句口令自动执行审计闭环（Antigravity / Claude Code / Codex 通用）

用户无需复制 `docs/SWARM_AUDIT_PROMPT.md` 内容。AI 收到以下口令后按流程自动读取文档执行：

> **跨工具执行说明**：
> - **Antigravity**：使用原生 `swarm` 工具 + `swarm_pane` 技能（用户发送 `/swarm 全量审计` / `/swarm 增量复审`）。
> - **Claude Code / Codex**：无 `/swarm` 命令，用户直接发送 `全量审计` / `增量复审`；使用各自原生并行只读 Subagent/Agent 工具执行同等角色分工（若环境未开启子代理，则按角色分步独立完成审查与实测核验）。
> - **权限与沙箱提示**：`TMPDIR=/tmp ./scripts/build_app.sh` 可完全在沙箱内离线运行；仅 `--probe`（联网）与 `pkill`/`open dist/ACC用量监测.app`（重启桌面程序）需要宿主机/网络权限。

### 1. 口令一：`/swarm 全量审计` 或 `全量审计`（阶段一）
1. 立即读取 `docs/SWARM_AUDIT_PROMPT.md` 第一节与 `CHANGELOG.md` 的 `Known-Deferred` 清单。
2. 启动 4 名并行只读审计员（架构/质量/安全/体验），在任务说明中完整植入第一节的绝对定级标尺、本机工具链约束与 Known-Deferred 清单。
3. 4 名审计员全部完成后，启动 1 名独立 Verifier，要求其对全部原始 ID 执行行号核对、`swift -e` 正则对抗实测、`NSHostingView`/`NSFont` 字宽实测与 SDK 头文件核验，输出去重后的 P0/P1/P2 清单、副作用护栏清单及 100% ID 核查下落表。
4. 清理退出所有并行代理，确认 `git status` 未引入任何仓库文件改动，向用户汇报通俗结论。

### 2. 口令二：`开始收敛修复`（阶段二）
1. 立即读取 `docs/SWARM_AUDIT_PROMPT.md` 第二节七条防回归护栏。
2. 按上轮 Verifier 确认清单，聚焦修复全部 P0/P1（及零风险高收益 P2），逐项执行同类模式横向清扫（Sibling Sweep）与五项微观自检。
3. 为每项安全/并发/解析/网络修复补充针对性回归测试，并复核 `@Test` 标题与断言一致。
4. 执行本手册 Step 2 全套端到端验收，更新 `CHANGELOG.md` 的 `[Unreleased]` 与 `Known-Deferred` 清单，在当前功能分支提交。

### 3. 口令三：`/swarm 增量复审` 或 `增量复审`（阶段三）
1. 立即读取 `docs/SWARM_AUDIT_PROMPT.md` 第三节与 `CHANGELOG.md` 的 `Known-Deferred` 清单，运行 `git diff main...HEAD --stat` 获取精确改动文件清单。
2. 启动 2 名只读复审员（回归与并发/安全复审员 + 交互与状态机复审员），完成后启动 1 名独立 Verifier 实测过滤误报与情绪性升级。
3. 清理退出所有并行代理，给出明确裁决：
   - **PASS**：告知用户已通过封板验证，可直接说“发布新版本”；
   - **BLOCK**：列出极简阻断项清单，待用户回复“修完封板/do it”后仅针对阻断项定向补修、验收并结束，不再开启全量发散审计。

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
5. （可选）已合并的本地旧功能分支可删除 `git branch -d <branch-name>` 保持整洁。**严禁在未获用户明确要求时执行 `git push`。**
6. **同步到公开仓库（仅当用户明确说“发布到 GitHub”/“同步到 GitHub”时）**：公开仓库 [kooleelee/acc-usage-monitor](https://github.com/kooleelee/acc-usage-monitor) 只包含「当前代码快照」提交，**绝不能**把本地仓库加为它的远端、推送本地 `main` 或旧标签（`v1.1.0`、`v1.2.0` 的历史含已删除的读取 Claude 凭证代码，见 `BL-009`）。做法：
   ```bash
   # 在会话临时目录里操作；gh 已登录 kooleelee（/opt/homebrew/bin/gh）
   gh repo clone kooleelee/acc-usage-monitor <tmp>/public && cd <tmp>/public
   git rm -rq . && git -C <本仓库> archive vX.Y.Z | tar -x -C .
   git add -A && git -c user.name=koolee -c user.email=32923434+kooleelee@users.noreply.github.com commit -m "release: vX.Y.Z"
   git tag -a vX.Y.Z -m "vX.Y.Z" && git push origin main vX.Y.Z
   gh release create vX.Y.Z <本仓库>/dist/ACCUsageMonitor-vX.Y.Z-macOS-arm64.zip --repo kooleelee/acc-usage-monitor --title vX.Y.Z --notes-file <该版本 CHANGELOG 段落>
   ```
   推送前先扫描快照：不得含密钥、真实邮箱或本机路径（`/Users/<真实用户名>`）。提交作者只用 GitHub 的 noreply 邮箱。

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
   - **彻底撤销 `main` 上某次问题提交**：优先用 `git revert <commit>`（保留可追溯历史，不重写公开历史）。
4. 重启桌面小组件并向用户确认旧版已恢复正常。
