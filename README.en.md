<p align="center"><img src="docs/images/app-icon.png" width="128" alt="ACC Usage Monitor app icon"></p>

# ACC Usage Monitor — a macOS desktop and menu bar widget

[简体中文](README.md) | English

A lightweight native macOS widget (SwiftUI + AppKit) that shows the remaining quota and reset countdowns of **Codex**, **Claude Code** and **Antigravity**, on the desktop and in the menu bar — and can start an untouched 5-hour countdown early so full quota cycles don't sit idle. **ACC** stands for the three services it watches: **A**ntigravity · **C**laude Code · **C**odex.

> The app's interface is currently in **Simplified Chinese** only.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-snapshot-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/widget-snapshot-light.png">
  <img src="docs/images/widget-snapshot-light.png" width="682" alt="ACC Usage Monitor screenshot: standard card, mini card and menu bar strip">
</picture>
</p>

<p align="center"><sub>Left: standard card · Top right: mini card · Bottom right: menu bar strip (demo data; follows the system light/dark appearance)</sub></p>

<p align="center"><a href="https://github.com/kooleelee/acc-usage-monitor/releases/latest"><b>Download the latest version</b></a> · macOS 14+ · Apple silicon · <a href="#install">How to install</a></p>

## Start 5-hour countdowns early

> A 5-hour quota window only starts ticking after your first message. Every hour it sits untouched at `100%` pushes your next reset further back.

Before you start work in the morning, between meetings, or while you're focused on another tool, an unstarted window quietly costs you reset cycles over the course of the day. With **full-quota countdown trigger**, a minimal isolated message starts the clock as soon as a 5-hour window is full and untouched — at negligible cost, bringing the next reset forward and improving your daily token utilisation without changing how you work.

- **Manual by default, automatic when you want it.** Defaults to 「仅手动触发」 (manual only), so nothing is sent without your say-so. The widget looks unchanged at rest: hover and click an untouched `100%` 5-hour tile on the standard card (also supported on the mini card's 5-hour cell and the menu bar dropdown row), or switch 「满额触发计时」 to 「自动触发」 to handle all enabled services automatically.
- **Stays active while the screen is off, with clear guardrails.** In automatic mode, background refreshes and triggers keep running while the display sleeps or the screen is locked (as long as the Mac stays awake), while UI timers still pause to save power. A 30-minute cooldown prevents repeat sends, and triggers never run when the weekly quota is exhausted.
- **Isolated and clean.** Each service runs through its own official CLI with a minimal prompt: Codex in an `--ephemeral` read-only sandbox, Claude Code with tools, user settings and session persistence turned off, and Antigravity using the lightest available Gemini model before cleaning up the temporary conversation. Your workspace stays untouched and your chat history stays clean.

## Features

- **Reads the official local CLIs. You don't paste cookies or tokens.**
  - **Codex**: the `account/rateLimits/read` JSON-RPC call of `codex app-server --stdio`. It returns the 5-hour and weekly quota, the plan and free resets.
  - **Claude Code**: the CLI's local `/usage` command, `claude -p "/usage"`, which uses no tokens. Each run is isolated: no user settings, hooks, plugins, MCP servers or tools are loaded, and no session is saved. It reads the 5-hour, weekly and per-model (Sonnet / Opus) quota; the plan comes from `claude auth status --json`. Claude Code handles its own sign-in and token renewal.
  - **Antigravity**: `agy usage --json`, which returns the Gemini 5-hour and weekly quota.
- **Choose which services to monitor.** A service you switch off gets no background requests at all.
- **See at a glance what needs attention.** Colour depends only on the remaining percentage, in five steps: no colour at 50% or more, a yellow number below 50%, a yellow tile below 30%, a red tile below 10%, and an hourglass with the time until recovery at 0% (to the minute, e.g. `2h28m`, in the menu bar and mini card too). Each tile follows only its own quota. Old data after a failed refresh gets a grey dashed border.
- **Minimal text.** Only the `5小时 | 每周` (5-hour | weekly) column labels and `Codex` / `Claude` / `Agy`. The update time and refresh button appear on hover; the plan is in the tooltip.
- **Two card styles** (menu 「卡片样式」): standard, or a tiny vertical mini card with only icons and numbers. The card follows the system light/dark appearance and can sit on the desktop or float above windows.
- **One click to sign in to Claude again.** When your Claude login ends, click 「登录」 (Sign in) on the widget, the Claude icon, or the error row in the menu bar menu. The browser opens, and your quota refreshes once you finish. Hover to see whether the login reached its time limit or stopped working early. For Codex and Antigravity, a click copies the sign-in command.
- **Menu bar strip**: each service's icon with its 5-hour/weekly numbers, e.g. `92/28`, coloured by the same five steps.
- **Low power use.** Timers adapt to what's shown, pause while the screen is locked or the display sleeps (background refreshes pause too by default; in auto-trigger mode they keep running until the Mac sleeps), and refresh after wake. The app refreshes once on its own after a quota resets.

## Requirements and installation

- **macOS 14 or later, Apple silicon (M-series) only.**
- **At least one CLI installed and signed in.**
  - Codex: `codex`; sign in with `codex login`.
  - Claude Code: `claude`; sign in with `claude auth login`.
  - Antigravity: `agy`; sign in with `agy login`.
- **Install the CLIs in a common location.** Apps opened from Finder or the Dock don't see the PATH set in your shell, so the app only looks in common folders. These cover Homebrew, npm, nvm and the like; see "Can't find a CLI?" below for the full list.
- **First launch.** Only services whose CLI is installed are switched on. The others are marked 「（未安装）」 (not installed) in the 「监控服务」 (Services) menu; see [Where the menu is](#where-the-menu-is). If you install a CLI later, either tick it in that menu, or quit and reopen the app. Once you have picked services yourself, your choice always wins.
- **Proxy.** An HTTP/HTTPS proxy set in System Settings → Network → Proxies is passed to the CLIs. PAC files and SOCKS proxies are not; for those, configure the proxy in the CLI itself.

<details>
<summary>Can't find a CLI? See every folder the app checks</summary>

- `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `~/.cargo/bin`, `~/.npm-global/bin`, `~/.volta/bin`
- `~/.asdf/shims`, `~/.local/share/mise/shims`, `~/Library/pnpm`, `~/.bun/bin`
- Node versions managed by nvm or fnm
- `~/.claude/local`
- the folder bundled with the Antigravity app

If a native binary lives elsewhere (for example MacPorts' `/opt/local/bin`), symlink it: `ln -s "$(which codex)" ~/.local/bin/codex`. This isn't recommended for npm-installed CLIs, which may then fail to find `node`.

</details>

### Install

1. Download `ACCUsageMonitor-vX.Y.Z-macOS-arm64.zip` from the [Releases page](https://github.com/kooleelee/acc-usage-monitor/releases/latest), unzip it, and drag 「ACC用量监测」 into Applications.
2. **First open.** The app has no paid Apple Developer ID signature, so macOS says it can't be opened or verified. This is expected:
   1. Click **Done** (on macOS 14, **Cancel**). Do **not** click Move to Trash.
   2. Open System Settings → Privacy & Security. Near the bottom you'll see that 「ACC用量监测」 was blocked; click **Open Anyway**. When asked again, click **Open Anyway** and enter your login password.
   3. After that it opens normally.
3. The widget appears at the top right of the desktop, and the menu bar shows each service's icon with its 5-hour/weekly quota.

**Upgrading.** Quit the app from its menu first: while the old version is still running, opening the new copy just brings the old one back. Then replace the app in Applications with the new one; your settings are kept. If macOS blocks the new version the first time you open it, repeat step 2 and click **Open Anyway** again.

**New-version notifications.** The app itself never goes online, so it doesn't check for updates. To hear about new versions, click **Watch → Custom → Releases** at the top of the GitHub page. What changed in each version is on the [Releases page](https://github.com/kooleelee/acc-usage-monitor/releases).

### Where the menu is

Click the quota strip in the menu bar, right-click the widget, or hover over the standard card and click the 「···」 that appears at its top right (the mini card has no such button). All of them open the same menu. The labels are in Chinese:

| Menu item | Meaning |
|---|---|
| 立即刷新 / 正在刷新… | Refresh now / Refreshing… |
| 隐藏桌面小组件 / 显示桌面小组件 | Hide / show the desktop widget |
| 隐藏菜单栏额度 / 显示菜单栏额度 | Hide / show the quota in the menu bar |
| 监控服务 | Services to monitor (「（未安装）」 = CLI not installed) |
| 监控服务 → 全部开启 | Services → Enable all (click again to turn all off) |
| 卡片样式 → 标准 / 极简 | Card style → standard / mini |
| 窗口层级 → 贴在桌面（窗口下方）/ 始终置顶（窗口上方） | Window level → on the desktop (below windows) / always on top (above windows) |
| 自动刷新频率 → 每 N 分钟 | Auto-refresh → every N minutes |
| 满额触发计时 → 仅手动触发 / 自动触发 | Start untouched 5-hour countdown → manual only (default) / automatic |
| 退出 | Quit |

## Build, test and run

The project builds with the Command Line Tools alone; Xcode is not needed.

```bash
TMPDIR=/tmp ./scripts/build_app.sh   # unit tests (Swift Testing) + release build + code-signature check
open dist/ACC用量监测.app
```

Check every enabled data source from the command line:

```bash
./dist/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe
```

If you installed from Releases, run `/Applications/ACC用量监测.app/Contents/MacOS/ACCUsageMonitor --probe` instead. It exits with `0` when every enabled source works, and `1` with redacted diagnostics otherwise.

## Known limitations

- **Claude may show stale data while offline.** When offline or rate-limited, the Claude Code CLI returns a local snapshot up to an hour old as if it were fresh; nothing in its output tells the two apart. The widget then shows it as just updated, and the per-model weekly rows disappear for a while.
- **Claude usage under 1% shows as full (100%).** The CLI rounds usage down, so the percentage stays at 100%; a reset countdown next to it means the window has already started.

## Privacy

- **The app itself makes no network requests.** It collects and uploads nothing and has no analytics. All quota data comes from the official CLIs already signed in on your Mac:
  - Codex: `codex app-server --stdio`, calling only the rate-limit read. Only when you click to start a countdown or enable auto-trigger does it run an ephemeral, read-only `codex exec` with a minimal prompt.
  - Claude Code: `claude -p "/usage"` (a local command that costs no tokens; if a Claude Code version ever hands it to the model instead, the app pauses automatic queries as soon as it notices, so at most one query is spent) and `claude auth status --json` (only the sign-in state and plan are parsed; e-mail and other fields are neither parsed nor stored). When the login has ended, `claude auth login` runs only if you click to sign in; it opens the browser and stores the login itself. Only when you click to start a countdown or enable auto-trigger does it send a minimal isolated `claude -p` prompt (no tools, no settings, no saved session).
  - Antigravity: `agy usage --json`. Only when you click to start a countdown or enable auto-trigger does it query `agy models` to pick the lightest Gemini model, send a minimal prompt, and clean up the temporary conversation.
- Those CLIs contact their own official servers as they normally do. The app doesn't change that, except that it turns off Claude Code's error reporting and auto-update, and Antigravity's auto-update, for its own queries.
- **No credentials are read**, the Keychain is never touched, and you never enter accounts, cookies or keys. This holds since v1.3.0; earlier versions read Claude's credentials directly (see the [CHANGELOG](CHANGELOG.md)).
- The CLIs get only an allow-listed set of environment variables (such as `HOME`, `PATH` and proxy settings). Other variables in your shell, such as API keys, are not passed on.
- Local data, none of it account information:
  - a quota cache (including the plan name and the date your Claude login ends, which is used only to explain why a login stopped working) and a single-instance lock file, in the app's folder under `~/Library/Application Support/`, readable by your user only;
  - UI settings (enabled services, refresh interval, auto-trigger switch and cooldown timestamps, window level and position) in the system preferences;
  - empty private temporary folders used when querying Claude or running isolated countdown triggers.
- Sensitive values in system logs are marked private. Error messages are redacted before display: e-mail addresses, user names in paths and tokens are removed.

## Contributing

Issues and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).

### About the AI-collaboration documents

This project was built and is maintained by a non-technical product owner working with AI coding assistants. `AGENTS.md`, `CLAUDE.md` and the playbooks, audit templates and backlog under `docs/` are working rules written for those assistants. Codex and Antigravity load `AGENTS.md` automatically, and Claude Code loads `CLAUDE.md`; the files under `docs/` are read when needed. They are all in Chinese. Users and contributors don't need to read them. If you develop with an AI assistant yourself, they make it follow this project's build, test and security rules.

## License and disclaimer

- Released under the [MIT License](LICENSE).
- This is a personal open-source project. It is not affiliated with OpenAI, Anthropic or Google. Codex, Claude, Claude Code, Gemini and Antigravity are trademarks of their respective owners. Quota figures shown by the official services are authoritative.
