@AGENTS.md

## Claude Code 专项说明
- 本文件通过 `@AGENTS.md` 复用项目唯一协作总纲，请严格遵守其中全部规则、本机工具链红线与 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md)。
- **多角色审计执行方式**：Claude Code 无 `/swarm` 命令。当用户说 **`全量审计`** 或 **`增量复审`** 时，请读取 [`docs/SWARM_AUDIT_PROMPT.md`](docs/SWARM_AUDIT_PROMPT.md) 对应章节，使用 Claude Code 原生并行只读子代理（Agent / Subagent）分别承担审计/复审角色与独立 Verifier，禁止修改任何文件。
- **构建与测试**：本机仅安装 CommandLineTools（无 Xcode），请勿直接运行裸 `swift test`；统一运行 `TMPDIR=/tmp ./scripts/build_app.sh` 即可一次完成 Swift Testing 单测、Release 编译与签名校验。
