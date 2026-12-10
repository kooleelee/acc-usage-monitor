@AGENTS.md

## Claude Code 专项说明
- 本文件通过 `@AGENTS.md` 复用项目唯一协作总纲，请严格遵守其中全部规则、本机工具链红线与 [`docs/AGENT_PLAYBOOK.md`](docs/AGENT_PLAYBOOK.md)。
- **审计执行方式**：Claude Code 无 `/swarm` 命令。当用户说 **`全量审计`** 或 **`增量复审`** 时，请读取 [`docs/SWARM_AUDIT_PROMPT.md`](docs/SWARM_AUDIT_PROMPT.md) 对应章节，按改动范围决定是否用只读子代理分路审查（小范围一人完成即可），交付前做一次独立核验；审计与复审不修改任何文件。
- **构建与测试**：本机仅安装 CommandLineTools（无 Xcode），裸 `swift test` 找不到测试框架路径，用 `TMPDIR=/tmp ./scripts/build_app.sh`（单测 + Release 编译 + 签名校验）；改动完成后的验收用 `TMPDIR=/tmp ./scripts/acceptance.sh`。
