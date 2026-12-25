# 参与贡献 / Contributing

简体中文在前，English below.

## 简体中文

感谢你愿意改进 ACC 用量监测！提交前请留意以下约定。

### 开发环境
- macOS 14 及以上、Apple 芯片；只需要 Apple Command Line Tools，**不需要 Xcode**。
- 构建与测试统一使用：`TMPDIR=/tmp ./scripts/build_app.sh`。它会依次运行全部单元测试（Swift Testing）、Release 编译与签名校验。请不要直接运行 `swift test`：仅有 Command Line Tools 时缺少测试框架路径，脚本已经处理好了。
- 自检数据源：`./dist/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe`。
- 一键完整验收：`TMPDIR=/tmp ./scripts/acceptance.sh`（在上面两步之外，还会重启应用并检查有没有新的崩溃日志；会关闭正在运行的本应用）。

### 代码约定
- 部署目标为 macOS 14：不要使用 macOS 15 及以上才有的 API（例如 `Synchronization.Mutex`，请用 `OSAllocatedUnfairLock`）。
- `WidgetView.swift` 里不要使用 `@State`（Command Line Tools 不带 SwiftUI 宏插件），视图状态放在 `WidgetUIState`。
- 不要削弱现有的安全措施：环境变量白名单与路径校验（`CLIEnvironment`）、脱敏（`Sanitizer`）、私有日志、缓存目录权限（`0700` / `0600`）、单实例锁。
- 修复缺陷或新增功能时，请在 `Tests/` 里补对应的回归测试。
- 界面文字目前为简体中文；新增文案请保持一致。
- 提交信息使用 [Conventional Commits](https://www.conventionalcommits.org/zh-hans/)（如 `fix: …`、`feat: …`），并在 `CHANGELOG.md` 的 `[Unreleased]` 下记一笔。

### 报告问题
- 提 Issue 时请附上 macOS 版本、出问题的服务，以及 `--probe` 自检的输出（已脱敏，但发出前仍请自己看一遍）。从 Releases 安装的，在「终端」里运行：
  ```bash
  /Applications/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe
  ```
- **安全问题请不要公开提 Issue**，请使用仓库的私密漏洞报告（GitHub「Security → Report a vulnerability」）。

### 使用 AI 助手开发
仓库里的 `AGENTS.md`、`CLAUDE.md` 和 `docs/` 是给 AI 编程助手看的工作规则：Codex、Antigravity 会自动读取 `AGENTS.md`，Claude Code 会自动读取 `CLAUDE.md`，`docs/` 里的文件由助手按需查阅。你用 AI 助手参与开发时，它会遵守这些规则；不用 AI 助手的话，可以忽略它们。

## English

Thanks for helping improve ACC Usage Monitor! Please keep the following in mind.

### Environment
- macOS 14 or later on Apple silicon. The Apple Command Line Tools are enough; **Xcode is not required**.
- Build and test with `TMPDIR=/tmp ./scripts/build_app.sh`. It runs every unit test (Swift Testing), then the release build, then the code-signature check. Please don't run `swift test` directly: with the Command Line Tools alone it can't find the testing framework, and the script handles that for you.
- To check every data source: `./dist/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe`.
- Full acceptance check: `TMPDIR=/tmp ./scripts/acceptance.sh`. On top of the two steps above, it restarts the app and looks for new crash reports (it quits the running copy of the app).

### Code rules
- The deployment target is macOS 14. Don't use APIs that need macOS 15 or later (for example `Synchronization.Mutex`; use `OSAllocatedUnfairLock` instead).
- Don't use `@State` in `WidgetView.swift`, because the Command Line Tools ship without the SwiftUI macro plugin. Keep view state in `WidgetUIState`.
- Don't weaken the existing safeguards:
  - the environment allow-list and path checks (`CLIEnvironment`)
  - redaction (`Sanitizer`)
  - private logging
  - cache permissions (`0700` / `0600`)
  - the single-instance lock
- Add a regression test under `Tests/` with every fix or feature.
- The UI is in Simplified Chinese; please keep new strings consistent.
- Use [Conventional Commits](https://www.conventionalcommits.org/) (`fix: …`, `feat: …`) and add a line under `[Unreleased]` in `CHANGELOG.md`.

### Reporting issues
- Please include your macOS version, the affected service and the output of `--probe`. That output is redacted, but please read it yourself before posting. If you installed from Releases, run this in Terminal:
  ```bash
  /Applications/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe
  ```
- **Please don't report security issues publicly.** Use the repository's private vulnerability reporting instead (GitHub → Security → Report a vulnerability).

### Working with AI assistants
`AGENTS.md`, `CLAUDE.md` and `docs/` are working rules for AI coding assistants. Codex and Antigravity load `AGENTS.md` automatically, Claude Code loads `CLAUDE.md`, and the files under `docs/` are read when needed. If you develop with one of these assistants, it will follow them. If you don't, you can ignore those files.
